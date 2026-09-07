#!/usr/bin/env python3
"""점검 전환과 일반 배포가 함께 사용하는 이미지 스키마 검증."""
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


def run(args):
    return subprocess.check_output(args, text=True).strip()


def jar_migrations(path):
    result = {}
    def collect(archive, prefix):
        for name in archive.namelist():
            relative = name.removeprefix(prefix)
            if name.startswith(prefix) and relative.startswith("V") and relative.endswith(".sql"):
                if relative in result:
                    raise ValueError("중복 마이그레이션: " + relative)
                result[relative] = hashlib.sha256(archive.read(name)).hexdigest()
    with zipfile.ZipFile(path) as app:
        collect(app, "BOOT-INF/classes/db/migration/")
        for name in app.namelist():
            if name.startswith("BOOT-INF/lib/weasel-core-") and name.endswith(".jar"):
                with zipfile.ZipFile(io.BytesIO(app.read(name))) as core:
                    collect(core, "db/migration/")
    if not result:
        raise ValueError("이미지에 공유 마이그레이션이 없습니다.")
    return result


def inspect_image(image, source_sha=None):
    if source_sha:
        revision = run(["docker", "image", "inspect", "--format",
                        '{{ index .Config.Labels "org.opencontainers.image.revision" }}', image])
        if revision != source_sha:
            raise ValueError("이미지 revision과 릴리스 커밋이 다릅니다.")
    container = run(["docker", "create", "--entrypoint", "/bin/true", image])
    try:
        with tempfile.TemporaryDirectory(prefix="backend-image-") as folder:
            path = Path(folder) / "application.jar"
            subprocess.run(["docker", "cp", container + ":/app/application.jar", str(path)], check=True)
            return jar_migrations(path)
    finally:
        subprocess.run(["docker", "rm", container], check=True, stdout=subprocess.DEVNULL)


def require_floor(migrations, floor):
    for name, checksum in floor["migrations"].items():
        if migrations.get(name) != checksum:
            raise ValueError("현재 DB와 호환되지 않는 이미지: " + name)


if __name__ == "__main__":
    try:
        image, floor_path = sys.argv[1:]
        require_floor(inspect_image(image), json.loads(Path(floor_path).read_text()))
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        print("백엔드 이미지 검증 실패: " + str(exc), file=sys.stderr)
        sys.exit(1)
