"""API 상태 카드 설정과 종료·장애·전환 시 PromQL 결과를 검증한다."""
import copy
import json
import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODULE = runpy.run_path(str(ROOT / 'scripts/configure-api-status-dashboard.py'))


class ApiStatusTest(unittest.TestCase):
    def test_only_status_card_changes_and_rejects_missing_card(self):
        card = {
            'title': 'API', 'type': 'stat', 'targets': [],
            'options': {'reduceOptions': {'calcs': ['lastNotNull']}},
            'fieldConfig': {'defaults': {'mappings': [
                {'type': 'value', 'options': {'0': {'text': '연결 끊김'}, '1': {'text': '정상'}}}
            ]}},
        }
        history = {'title': 'API 요청 이력', 'type': 'timeseries', 'targets': [{'range': True}]}
        dashboard = {'panels': [card, copy.deepcopy(history)]}
        MODULE['configure'](dashboard)
        self.assertEqual(dashboard['panels'][1], history)
        self.assertTrue(card['targets'][0]['instant'])
        self.assertFalse(card['targets'][0]['range'])
        self.assertEqual(card['options']['reduceOptions']['calcs'], ['last'])
        self.assertEqual(card['fieldConfig']['defaults']['mappings'][0]['options']['0']['text'], '연결 끊김')
        configured = copy.deepcopy(dashboard)
        MODULE['configure'](dashboard)
        self.assertEqual(dashboard, configured)
        with self.assertRaises(ValueError):
            MODULE['configure']({'panels': [history]})

    def test_prometheus_slot_states(self):
        def series(color, values):
            return {'series': 'up{environment="prod",job="weasel-api",instance="weasel-api-' + color + '"}', 'values': values}

        cases = [
            ('종료된 블루의 과거 정상 값 무시', [series('blue', '1+0x4 stale _x20'), series('green', '1+0x25')], 0, 1),
            ('롤백 후 그린 종료', [series('blue', '1+0x25'), series('green', '1+0x4 stale _x20')], 1, 0),
            ('관찰 중 두 슬롯 정상', [series('blue', '1+0x25'), series('green', '1+0x25')], 1, 1),
            ('실행 중 수집 실패', [series('blue', '0+0x25'), series('green', '1+0x25')], 0, 1),
            ('전체 연결 실패', [series('blue', '0+0x25'), series('green', '0+0x25')], 0, 0),
            ('수집 대상 전체 없음', [], 0, 0),
        ]
        tests = []
        for name, inputs, blue, green in cases:
            tests.append({'name': name, 'interval': '1m', 'input_series': inputs,
                          'promql_expr_test': [{'expr': MODULE['API_STATUS_QUERY'], 'eval_time': '20m',
                                               'exp_samples': [
                                                   {'labels': '{instance="weasel-api-blue"}', 'value': blue},
                                                   {'labels': '{instance="weasel-api-green"}', 'value': green},
                                               ]}]})
        with tempfile.TemporaryDirectory(prefix='api-status-test-') as tmp:
            Path(tmp, 'tests.json').write_text(json.dumps({'evaluation_interval': '1m', 'tests': tests}))
            subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                            '--user', f'{os.getuid()}:{os.getgid()}', '--volume', tmp + ':/tests:ro', '--entrypoint', '/bin/promtool',
                            'prom/prometheus:v3.14.0', 'test', 'rules', '/tests/tests.json'], check=True)


if __name__ == '__main__':
    unittest.main()
