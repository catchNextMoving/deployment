import importlib.util
from pathlib import Path
import unittest
import os
import subprocess
import tempfile
from unittest.mock import patch, Mock
import json
import time
from contextlib import contextmanager, ExitStack
from io import StringIO

NGINX_IMAGE = 'nginx:1.28.3-alpine@sha256:a8b39bd9cf0f83869a2162827a0caf6137ddf759d50a171451b335cecc87d236'
spec = importlib.util.spec_from_file_location('exemption', Path(__file__).parents[1] / 'scripts' / 'nginx-loadtest-exemption.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ManualToggleTest(unittest.TestCase):
    @contextmanager
    def operator(self):
        with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
            root = Path(directory)
            state, runtime, target = root / 'state', root / 'runtime', root / 'nginx.conf'
            state.mkdir()
            target.write_text(ExemptionTest.source)
            for key, value in [('STATE', state), ('RUNTIME', runtime), ('TARGET', target)]:
                stack.enter_context(patch.object(module, key, value))
            # Unit tests must run without root on Linux too; test the ownership guard separately.
            stack.enter_context(patch.object(module, 'root_directory',
                                              side_effect=lambda path: path.mkdir(mode=0o700, exist_ok=True)))
            stack.enter_context(patch.object(module.subprocess, 'run', return_value=
                subprocess.CompletedProcess([], 0, stdout='not-found\n')))
            calls = stack.enter_context(patch.object(module, 'run'))
            output = stack.enter_context(patch('sys.stdout', new_callable=StringIO))
            stack.enter_context(patch('sys.stderr', new_callable=StringIO))
            yield state, runtime, target, calls, output

    def apply(self, *args):
        parser = module.argument_parser()
        module.apply(parser.parse_args(args), parser)

    def test_default_on_is_manual_and_off_is_repeatable(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('on', '--ip', '172.30.1.9')
            self.assertIsNone(json.loads((state / 'active.json').read_text())['minutes'])
            self.assertTrue((runtime / 'client.conf').exists())
            self.assertFalse(any(c.args[0] == '/usr/bin/systemd-run' for c in calls.call_args_list))
            self.assertIn('until explicit off or server reboot', output.getvalue())
            self.apply('off')
            self.apply('off')
            self.assertFalse((state / 'active.json').exists())
            self.assertFalse((runtime / 'client.conf').exists())
            self.assertEqual(target.read_text(), ExemptionTest.source)

    def test_enable_disable_aliases_and_long_optional_expiry(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('enable', '--ip', '172.30.1.9', '--minutes', '120')
            calls.assert_any_call('/usr/bin/systemd-run', '--collect', '--unit=' + module.UNIT,
                                 '--on-active=120m', '/usr/bin/python3', str(state / 'restore.py'), 'disable')
            self.assertEqual(json.loads((state / 'active.json').read_text())['minutes'], 120)
            self.apply('disable')
            self.assertEqual(target.read_text(), ExemptionTest.source)

    def test_same_on_does_not_reschedule_or_reload(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('on', '--ip', '172.30.1.9', '--minutes', '90')
            before = (state / 'active.json').read_bytes()
            calls.reset_mock()
            self.apply('on', '--ip', '172.30.1.9', '--minutes', '90')
            calls.assert_not_called()
            self.assertEqual((state / 'active.json').read_bytes(), before)

    def test_explicit_off_required_to_change_ip_or_timer_mode(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('on', '--ip', '172.30.1.9', '--minutes', '30')
            before = target.read_bytes()
            for args in [('on', '--ip', '172.30.1.9'), ('on', '--ip', '172.30.1.10')]:
                with self.subTest(args=args), self.assertRaises(SystemExit):
                    self.apply(*args)
                self.assertEqual(target.read_bytes(), before)
            self.apply('off')
            self.apply('on', '--ip', '172.30.1.9')
            self.assertIsNone(json.loads((state / 'active.json').read_text())['minutes'])

    def test_invalid_arguments_make_no_configuration_changes(self):
        with self.operator() as (state, runtime, target, calls, output):
            for args in [('on',), ('on', '--ip', '172.30.1.9', '--minutes', '0'),
                         ('on', '--ip', '172.30.1.9', '--minutes', '-1'),
                         ('off', '--minutes', '30'), ('status', '--ip', '172.30.1.9')]:
                with self.subTest(args=args), self.assertRaises(SystemExit):
                    self.apply(*args)
                self.assertFalse((state / 'active.json').exists())
                self.assertEqual(target.read_text(), ExemptionTest.source)
            calls.assert_not_called()

    def test_manual_enable_failure_restores_baseline(self):
        for failed_command in ('/usr/sbin/nginx', '/usr/bin/systemctl'):
            with self.subTest(failed_command=failed_command), self.operator() as (state, runtime, target, calls, output):
                failed = False

                def fail_once(*args):
                    nonlocal failed
                    if not failed and args[0] == failed_command:
                        failed = True
                        raise RuntimeError('simulated activation failure')

                calls.side_effect = fail_once
                with self.assertRaisesRegex(RuntimeError, 'simulated'):
                    self.apply('on', '--ip', '172.30.1.9')
                self.assertEqual(target.read_text(), ExemptionTest.source)
                self.assertFalse((runtime / 'client.conf').exists())
                self.assertFalse((state / 'active.json').exists())

    def test_optional_timer_failure_does_not_leave_exception(self):
        with self.operator() as (state, runtime, target, calls, output):
            def fail_timer(*args):
                if args[0] == '/usr/bin/systemd-run':
                    raise RuntimeError('timer failed')

            calls.side_effect = fail_timer
            with self.assertRaisesRegex(RuntimeError, 'timer failed'):
                self.apply('on', '--ip', '172.30.1.9', '--minutes', '120')
            self.assertEqual(target.read_text(), ExemptionTest.source)
            self.assertFalse((runtime / 'client.conf').exists())
            self.assertFalse((state / 'active.json').exists())

    def test_stale_restore_units_are_stopped_before_new_state(self):
        with self.operator() as (state, runtime, target, calls, output):
            with patch.object(module.subprocess, 'run', return_value=
                              subprocess.CompletedProcess([], 0, stdout='loaded\n')):
                self.apply('on', '--ip', '172.30.1.9')
            self.assertEqual(calls.call_args_list[0].args, ('/usr/bin/systemctl', 'stop', module.UNIT + '.timer'))
            self.assertEqual(calls.call_args_list[1].args, ('/usr/bin/systemctl', 'stop', module.UNIT + '.service'))

    def test_cannot_stop_old_timer_refuses_manual_enable(self):
        with self.operator() as (state, runtime, target, calls, output):
            with patch.object(module.subprocess, 'run', return_value=
                              subprocess.CompletedProcess([], 0, stdout='loaded\n')):
                calls.side_effect = RuntimeError('cannot stop stale timer')
                with self.assertRaisesRegex(RuntimeError, 'stale timer'):
                    self.apply('on', '--ip', '172.30.1.9')
            self.assertFalse((state / 'active.json').exists())
            self.assertEqual(target.read_text(), ExemptionTest.source)

    def test_status_reports_reboot_and_off_cleans_metadata(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('status')
            self.assertIn('OFF:', output.getvalue())
            self.apply('on', '--ip', '172.30.1.9')
            self.apply('status')
            self.assertIn('ON configured:', output.getvalue())
            (runtime / 'client.conf').unlink()
            self.apply('status')
            self.assertIn('runtime rule absent', output.getvalue())
            with self.assertRaises(SystemExit):
                self.apply('on', '--ip', '172.30.1.9')
            self.apply('off')
            self.assertFalse((state / 'active.json').exists())

    def test_missing_metadata_is_not_reported_as_already_off(self):
        with self.operator() as (state, runtime, target, calls, output):
            target.write_text(module.transform(ExemptionTest.source, '172.30.1.9'))
            for action in ('off', 'status'):
                with self.subTest(action=action), self.assertRaisesRegex(RuntimeError, 'without metadata'):
                    self.apply(action)

    def test_root_directory_rejects_nonroot_owner_and_symlinks(self):
        for symlink, owner in [(True, 0), (False, 1000)]:
            directory = Mock()
            directory.is_symlink.return_value = symlink
            directory.stat.return_value.st_uid = owner
            with self.subTest(symlink=symlink, owner=owner), patch.object(module.os, 'chmod') as chmod:
                with self.assertRaisesRegex(RuntimeError, 'root-owned'):
                    module.root_directory(directory)
                chmod.assert_not_called()

    def test_status_does_not_mislabel_old_timer_as_manual(self):
        with self.operator() as (state, runtime, target, calls, output):
            self.apply('on', '--ip', '172.30.1.9', '--minutes', '30')
            metadata = json.loads((state / 'active.json').read_text())
            del metadata['minutes']
            del metadata['ip']
            (state / 'active.json').write_text(json.dumps(metadata))
            self.apply('status')
            self.assertIn('legacy expiry', output.getvalue())


class ExemptionTest(unittest.TestCase):
    source = module.ORIGINAL + '\nlimit_req_zone $oauth zone=oauth:10m rate=10r/m;\nserver {\n' \
        'add_header Referrer-Policy strict-origin-when-cross-origin always;\n' \
        'location /api/ { limit_req zone=catchnext_api_per_ip burst=20 nodelay; }\n}'

    def test_repository_tls_template_and_runtime_install_contract(self):
        root = Path(__file__).parents[1]
        source = (root / 'nginx/catchnexttrading-tls.conf').read_text(encoding='utf-8')
        result = module.transform(source, '172.30.1.9')
        self.assertEqual(result.count('include /run/catchnext-loadtest-nginx/*.conf;'), 1)
        self.assertEqual(result.count('limit_req zone=catchnext_loadtest_api_per_ip '),
                         source.count('limit_req zone=catchnext_api_per_ip '))
        oauth = 'limit_req zone=catchnext_oauth_per_ip burst=5 nodelay;'
        self.assertEqual(result.count(oauth), source.count(oauth))
        sync = (root / 'scripts/sync-runtime.sh').read_text(encoding='utf-8')
        self.assertIn('for directory in compose infra monitoring nginx scripts systemd;', sync)
        self.assertIn('cp -a "${SOURCE_ROOT}/${directory}/." "${RUNTIME_ROOT}/${directory}/"', sync)

    def test_http_bootstrap_is_rejected_without_modification(self):
        source = (Path(__file__).parents[1] / 'nginx/catchnexttrading.conf').read_text(encoding='utf-8')
        with self.assertRaisesRegex(ValueError, 'header anchor'):
            module.transform(source, '172.30.1.9')

    def test_exact_address_and_oauth_preservation(self):
        result = module.transform(self.source, '172.30.1.9')
        self.assertEqual(module.runtime_rule('172.30.1.9'),
                         'if ($remote_addr = 172.30.1.9) { set $catchnext_loadtest_client 1; }\n')
        self.assertIn('include /run/catchnext-loadtest-nginx/*.conf;', result)
        self.assertNotIn('172.30.1.9', result)
        self.assertNotIn('geo $catchnext_loadtest_client', result)
        self.assertIn('set $catchnext_loadtest_client 0;', result)
        self.assertIn('default $binary_remote_addr;', result)
        self.assertNotIn('{{', result)
        self.assertNotIn('}}', result)
        self.assertIn('limit_req_zone $oauth zone=oauth:10m rate=10r/m;', result)
        self.assertIn('X-Catchnext-Loadtest-Exempt', result)
        self.assertIn(module.ORIGINAL, result)
        self.assertIn('limit_req zone=catchnext_loadtest_api_per_ip burst=20 nodelay;', result)

    def test_rejects_public_loopback_network_and_injection(self):
        for address in ['8.8.8.8', '127.0.0.1', '0.0.0.0', '192.0.2.1', '172.30.1.0/24', '172.30.1.9; default 1;']:
            with self.subTest(address=address), self.assertRaises(ValueError):
                module.transform(self.source, address)

    def test_rejects_unknown_or_already_modified_configuration(self):
        with self.assertRaises(ValueError):
            module.transform('unrelated config', '172.30.1.9')
        with self.assertRaises(ValueError):
            module.transform(module.transform(self.source, '172.30.1.9'), '172.30.1.9')

    def test_failed_restore_reload_can_be_retried(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            target = state / 'target.conf'
            original = self.source.encode()
            modified = module.transform(self.source, '172.30.1.9').encode()
            target.write_bytes(modified)
            (state / 'original.conf').write_bytes(original)
            (state / 'client.conf').write_text(module.runtime_rule('172.30.1.9'))
            (state / 'active.json').write_text(json.dumps({
                'original': module.digest(original), 'modified': module.digest(modified)}))
            with patch.object(module, 'STATE', state), patch.object(module, 'RUNTIME', state), \
                 patch.object(module, 'TARGET', target), patch.object(module.subprocess, 'run'), \
                 patch.object(module, 'run', side_effect=[None, RuntimeError('reload failed')]):
                with self.assertRaises(RuntimeError):
                    module.restore()
            self.assertEqual(target.read_bytes(), original)
            self.assertTrue((state / 'active.json').exists())
            self.assertFalse((state / 'client.conf').exists())
            with patch.object(module, 'STATE', state), patch.object(module, 'RUNTIME', state), \
                 patch.object(module, 'TARGET', target), patch.object(module.subprocess, 'run'), patch.object(module, 'run'):
                module.restore()
            self.assertFalse((state / 'active.json').exists())

    def test_restore_never_overwrites_an_unrelated_configuration_change(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            target = state / 'target.conf'
            target.write_bytes(b'unrelated configuration')
            (state / 'original.conf').write_bytes(b'original')
            (state / 'client.conf').write_text(module.runtime_rule('172.30.1.9'))
            (state / 'active.json').write_text(json.dumps({
                'original': module.digest(b'original'), 'modified': module.digest(b'modified')}))
            with patch.object(module, 'STATE', state), patch.object(module, 'RUNTIME', state), \
                 patch.object(module, 'TARGET', target), patch.object(module, 'run') as run:
                with self.assertRaisesRegex(RuntimeError, 'manual reconciliation'):
                    module.restore()
                self.assertEqual(run.call_count, 2)
            self.assertFalse((state / 'client.conf').exists())
            self.assertEqual(target.read_bytes(), b'unrelated configuration')

    @unittest.skipUnless(os.environ.get('RUN_NGINX_DOCKER') == 'yes', 'opt-in Docker syntax check')
    def test_nginx_accepts_the_generated_configuration(self):
        with tempfile.TemporaryDirectory(prefix='nginx-loadtest-check-') as directory:
            config = Path(directory) / 'nginx.conf'
            source = self.source.replace('limit_req_zone $oauth zone=oauth:10m rate=10r/m;',
                                         'limit_req_zone $binary_remote_addr zone=oauth:10m rate=10r/m;')
            config.write_text('events {}\nhttp {\n' + module.transform(source, '172.30.1.9') + '\n}\n')
            rules = Path(directory) / 'rules'
            rules.mkdir()
            for mode in ('enabled', 'removed', 'reboot'):
                rule = rules / 'client.conf'
                if mode == 'enabled':
                    rule.write_text(module.runtime_rule('172.30.1.9'))
                else:
                    rule.unlink(missing_ok=True)
                command = ['docker', 'run', '--rm', '--network', 'none',
                           '--mount', f'type=bind,source={config},target=/tmp/test.conf,readonly']
                if mode != 'reboot':
                    command += ['--mount', f'type=bind,source={rules},target=/run/catchnext-loadtest-nginx,readonly']
                result = subprocess.run(command + [NGINX_IMAGE, 'nginx', '-t', '-c', '/tmp/test.conf'],
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f'{mode}: {result.stderr}')

    @unittest.skipUnless(os.environ.get('RUN_NGINX_DOCKER') == 'yes', 'opt-in Docker HTTP check')
    def test_real_requests_and_restore_after_unrelated_edit(self):
        # Isolated Nginx only: no production config, published ports, or real API traffic.
        with tempfile.TemporaryDirectory(prefix='nginx-loadtest-http-') as directory:
            state = Path(directory)
            rules = state / 'rules'
            rules.mkdir()
            state.chmod(0o755)
            rules.chmod(0o755)
            config = state / 'nginx.conf'
            (state / 'ok.txt').write_text('ok')
            (state / 'ok.txt').chmod(0o644)
            source = module.ORIGINAL + '''
limit_req_zone $binary_remote_addr zone=oauth:10m rate=1r/s;
server {
    listen 8080;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    limit_req_status 429;
    location /api/ { limit_req zone=catchnext_api_per_ip burst=2 nodelay; alias /test/; }
    location /oauth/ { limit_req zone=oauth burst=2 nodelay; alias /test/; }
}'''
            original = 'events {}\nhttp {\n' + source + '\n}\n'
            modified = module.transform(original, '172.30.1.9')
            # Lower only the fixture's API rate so small bursts deterministically hit the limit.
            modified = modified.replace('rate=10r/s;', 'rate=1r/s;')
            config.write_text(modified)
            container = subprocess.check_output([
                'docker', 'run', '-d', '--entrypoint', 'nginx',
                '--mount', f'type=bind,source={state},target=/test,readonly',
                '--mount', f'type=bind,source={rules},target=/run/catchnext-loadtest-nginx,readonly',
                NGINX_IMAGE, '-c', '/test/nginx.conf', '-g', 'daemon off;'], text=True).strip()
            self.assertRegex(container, r'^[0-9a-f]{64}$')
            try:
                address = subprocess.check_output(['docker', 'inspect', '--format',
                    '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}', container], text=True).strip()
                (rules / 'client.conf').write_text(module.runtime_rule(address))

                def nginx(*args):
                    subprocess.run(['docker', 'exec', container, 'nginx', '-c', '/test/nginx.conf', *args],
                                   check=True, capture_output=True, text=True, timeout=15)

                def request(host, path='api'):
                    # BusyBox wget hides response headers on 429; read the raw HTTP response.
                    response = subprocess.run(['docker', 'exec', '-i', container, 'busybox', 'nc',
                        '-w', '3', host, '8080'], input=f'GET /{path}/ok.txt HTTP/1.0\r\nHost: fixture\r\n\r\n'.encode(),
                        capture_output=True, timeout=10, check=True)
                    return (response.stdout + response.stderr).decode()

                def await_header(value):
                    for _ in range(30):
                        response = request(address)
                        if f'X-Catchnext-Loadtest-Exempt: {value}' in response:
                            return
                        time.sleep(0.1)
                    self.fail(f'Expected exemption header {value}: {response}')

                nginx('-t')
                nginx('-s', 'reload')
                await_header(1)
                for _ in range(6):
                    self.assertIn('200 OK', request(address))
                limited = [request('127.0.0.1') for _ in range(6)]
                self.assertTrue(any('429' in response for response in limited), limited)
                self.assertTrue(all('X-Catchnext-Loadtest-Exempt: 0' in response for response in limited), limited)
                oauth = [request(address, 'oauth') for _ in range(6)]
                self.assertTrue(any('429' in response for response in oauth), oauth)

                (state / 'original.conf').write_text(original)
                (state / 'active.json').write_text(json.dumps({
                    'original': module.digest((state / 'original.conf').read_bytes()),
                    'modified': module.digest(config.read_bytes())}))
                unrelated = config.read_bytes() + b'\n# unrelated operator edit\n'
                config.write_bytes(unrelated)

                def real_nginx_run(*args):
                    if args == ('/usr/sbin/nginx', '-t'):
                        nginx('-t')
                    elif args == ('/usr/bin/systemctl', 'reload', 'nginx'):
                        nginx('-s', 'reload')
                    else:
                        self.fail(f'Unexpected operating command: {args}')

                with patch.object(module, 'STATE', state), patch.object(module, 'RUNTIME', rules), \
                     patch.object(module, 'TARGET', config), patch.object(module, 'run', side_effect=real_nginx_run):
                    with self.assertRaisesRegex(RuntimeError, 'manual reconciliation'):
                        module.restore()
                self.assertEqual(config.read_bytes(), unrelated)
                self.assertFalse((rules / 'client.conf').exists())
                await_header(0)
                limited = [request(address) for _ in range(6)]
                self.assertTrue(any('429' in response for response in limited), limited)

                # A fresh Nginx process also starts with the volatile rule absent.
                subprocess.run(['docker', 'restart', container], check=True, capture_output=True, timeout=30)
                await_header(0)

                # Once the operator reconciles the unrelated edit, normal snapshot restore
                # must reload the baseline and remove metadata. Only systemd is simulated.
                config.write_text(modified)
                real_subprocess_run = subprocess.run

                def isolated_run(command, *args, **kwargs):
                    if command == ['/usr/bin/systemctl', 'stop', module.UNIT + '.timer']:
                        return subprocess.CompletedProcess(command, 0)
                    return real_subprocess_run(command, *args, **kwargs)

                with patch.object(module, 'STATE', state), patch.object(module, 'RUNTIME', rules), \
                     patch.object(module, 'TARGET', config), patch.object(module, 'run', side_effect=real_nginx_run), \
                     patch.object(module.subprocess, 'run', side_effect=isolated_run):
                    module.restore()
                self.assertEqual(config.read_bytes(), (state / 'original.conf').read_bytes())
                self.assertFalse((state / 'active.json').exists())
                for _ in range(30):
                    response = request(address)
                    if 'X-Catchnext-Loadtest-Exempt' not in response and 'HTTP/1.1' in response:
                        break
                    time.sleep(0.1)
                else:
                    self.fail(f'Baseline header still present after restore: {response}')
            finally:
                subprocess.run(['docker', 'rm', '-f', container], check=True, capture_output=True, timeout=30)


if __name__ == '__main__':
    unittest.main()
