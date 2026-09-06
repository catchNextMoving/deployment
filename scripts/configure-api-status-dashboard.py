#!/usr/bin/env python3
"""운영 API 슬롯의 현재 수집 상태를 현황 카드에 적용한다."""

import json
import sys
from pathlib import Path


API_STATUS_QUERY = (
    'max by (instance) (up{environment="prod",job="weasel-api"})'
    ' or on (instance) label_replace(vector(0), "instance", "weasel-api-blue", "", "")'
    ' or on (instance) label_replace(vector(0), "instance", "weasel-api-green", "", "")'
)


def configure(dashboard):
    panels = [p for p in dashboard["panels"] if p.get("title") == "API"]
    if len(panels) != 1 or panels[0].get("type") != "stat":
        raise ValueError("운영 현황의 API 상태 카드를 찾을 수 없습니다.")
    panel = panels[0]
    panel["targets"] = [{
        "refId": "A",
        "expr": API_STATUS_QUERY,
        "legendFormat": "{{instance}}",
        "instant": True,
        "range": False,
        "format": "time_series",
    }]
    panel["options"]["reduceOptions"]["calcs"] = ["last"]
    panel["description"] = (
        "조회 종료 시점의 API 수집 상태입니다. 현재 상태는 종료 시점을 now로 두고 확인하세요. "
        "블루·그린은 항상 표시하며, 종료되어 수집 대상에서 제거된 슬롯도 연결 끊김으로 표시합니다. "
        "정상 종료한 이전 슬롯의 연결 끊김은 전체 API 장애를 뜻하지 않습니다."
    )


if __name__ == "__main__":
    path = Path(sys.argv[1])
    dashboard = json.loads(path.read_text())
    configure(dashboard)
    path.write_text(json.dumps(dashboard, ensure_ascii=False, indent=2) + "\n")
