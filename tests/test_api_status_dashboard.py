"""API·검색서버 상태 카드 설정과 종료·장애·전환 시 PromQL 결과를 검증한다."""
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
    def test_only_status_cards_change_and_rejects_missing_card(self):
        api_card = {
            'title': 'API', 'type': 'stat', 'targets': [],
            'options': {'reduceOptions': {'calcs': ['lastNotNull']}},
            'fieldConfig': {'defaults': {'mappings': [
                {'type': 'value', 'options': {'0': {'text': '연결 끊김'}, '1': {'text': '정상'}}}
            ]}},
        }
        search_card = copy.deepcopy(api_card)
        search_card['title'] = 'Python 검색서버 수집'
        history = {'title': 'API 요청 이력', 'type': 'timeseries', 'targets': [{'range': True}]}
        dashboard = {'panels': [api_card, search_card, copy.deepcopy(history)]}
        MODULE['configure'](dashboard)
        self.assertEqual(dashboard['panels'][2], history)
        for card, query in (
            (api_card, MODULE['API_STATUS_QUERY']),
            (search_card, MODULE['SEARCH_STATUS_QUERY']),
        ):
            self.assertEqual(card['targets'][0]['expr'], query)
            self.assertTrue(card['targets'][0]['instant'])
            self.assertFalse(card['targets'][0]['range'])
            self.assertEqual(card['options']['reduceOptions']['calcs'], ['last'])
            self.assertEqual(card['fieldConfig']['defaults']['mappings'][0]['options']['0']['text'], '연결 끊김')
        configured = copy.deepcopy(dashboard)
        MODULE['configure'](dashboard)
        self.assertEqual(dashboard, configured)
        with self.assertRaises(ValueError):
            MODULE['configure']({'panels': [history]})
        with self.assertRaises(ValueError):
            MODULE['configure']({'panels': [copy.deepcopy(api_card)]})

    def test_prometheus_slot_states(self):
        cases = [
            ('종료된 블루의 과거 정상 값 무시', '1+0x4 stale _x20', '1+0x25', 0, 1),
            ('롤백 후 그린 종료', '1+0x25', '1+0x4 stale _x20', 1, 0),
            ('관찰 중 두 슬롯 정상', '1+0x25', '1+0x25', 1, 1),
            ('실행 중 수집 실패', '0+0x25', '1+0x25', 0, 1),
            ('전체 연결 실패', '0+0x25', '0+0x25', 0, 0),
            ('수집 대상 전체 없음', None, None, 0, 0),
        ]
        tests = []
        services = (
            ('API', 'weasel-api', 'weasel-api', MODULE['API_STATUS_QUERY']),
            ('검색서버', 'search-engine', 'search-engine', MODULE['SEARCH_STATUS_QUERY']),
        )
        for service_name, job, instance_prefix, query in services:
            for name, blue_values, green_values, blue, green in cases:
                inputs = []
                if blue_values is not None:
                    inputs.append({'series': f'up{{environment="prod",job="{job}",service="{job}",instance="{instance_prefix}-blue"}}',
                                   'values': blue_values})
                if green_values is not None:
                    inputs.append({'series': f'up{{environment="prod",job="{job}",service="{job}",instance="{instance_prefix}-green"}}',
                                   'values': green_values})
                tests.append({'name': f'{service_name}: {name}', 'interval': '1m', 'input_series': inputs,
                              'promql_expr_test': [{'expr': query, 'eval_time': '20m',
                                                   'exp_samples': [
                                                       {'labels': f'{{instance="{instance_prefix}-blue"}}', 'value': blue},
                                                       {'labels': f'{{instance="{instance_prefix}-green"}}', 'value': green},
                                                   ]}]})
        with tempfile.TemporaryDirectory(prefix='api-status-test-') as tmp:
            Path(tmp, 'tests.json').write_text(json.dumps({'evaluation_interval': '1m', 'tests': tests}))
            subprocess.run(['docker', 'run', '--rm', '--network', 'none',
                            '--user', f'{os.getuid()}:{os.getgid()}', '--volume', tmp + ':/tests:ro', '--entrypoint', '/bin/promtool',
                            'prom/prometheus:v3.14.0', 'test', 'rules', '/tests/tests.json'], check=True)


if __name__ == '__main__':
    unittest.main()
