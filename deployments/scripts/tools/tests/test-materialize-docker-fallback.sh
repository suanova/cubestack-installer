#!/bin/bash
# ============================================================
# test-materialize-docker-fallback.sh — docker save 兜底归档必须带 RepoTags(离线)
#
# 背景(2026-12-15 CodeRabbit):
#   skopeo 转换失败时 materializer 走 docker pull + docker save 兜底。Docker 28.3+
#   对 **digest 引用** save 时 manifest.json 的 RepoTags 为空; 消费端
#   tar_first_image_tag 读不到源镜像名, 有效 MACA 归档被当成"无法读取源镜像名"跳过。
#   修法: save 前先 `docker tag <digest-ref> <repo_tag>`, 让归档自描述。
#
# 机制: skopeo 桩固定失败; docker 桩记录 tag/save 参数并生成带 manifest.json 的 tar。
# 用法: bash deployments/scripts/tools/tests/test-materialize-docker-fallback.sh
# ============================================================
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
ONLINE="${REPO_ROOT}/deployments/scripts/tools/online"
TMP="$(mktemp -d -t cubestack-mat-fallback.XXXXXX)"
trap 'rm -rf "${TMP}"' EXIT
fail=0
chk() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "  FAIL $1: 期望[$2] 实际[$3]"; fail=1; fi; }

mkdir -p "${TMP}/bin" "${TMP}/baseline/versions" "${TMP}/offline"
cat > "${TMP}/baseline/versions/base.yaml" <<'EOF'
schema: 1
kubespray:
  version: v2.32.0
env:
  KUBESPRAY_VERSION: v2.32.0
images:
  - key: test:demo
    catalog_id: test/demo
    version: v1
    dest: offline-files/test
    tar: demo-v1.tar
EOF
cat > "${TMP}/index.json" <<'EOF'
{"schema": 1, "images": [{
  "id": "test/demo",
  "source": "registry.test/demo",
  "target": "harbor.isuanova.com/mirrors/registry.test/demo",
  "versions": [{"tag": "v1",
                "digest": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
                "platforms": ["linux/amd64"]}]
}]}
EOF

cat > "${TMP}/bin/skopeo" <<'EOF'
#!/bin/bash
# 强制走 docker save 兜底
exit 1
EOF
cat > "${TMP}/bin/docker" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "docker $*" >> "${DOCKER_LOG:?}"
case "$1" in
    pull) exit 0 ;;
    inspect) echo amd64; exit 0 ;;
    tag) exit 0 ;;
    save)
        ref="$2"; out="${@: -1}"
        python3 -I - "$ref" "$out" <<'PY'
import io, json, sys, tarfile
ref, out = sys.argv[1], sys.argv[2]
data = json.dumps([{"Config": "config.json", "RepoTags": [ref], "Layers": []}]).encode()
with tarfile.open(out, "w") as t:
    ti = tarfile.TarInfo("manifest.json"); ti.size = len(data)
    t.addfile(ti, io.BytesIO(data))
PY
        exit 0 ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${TMP}/bin/skopeo" "${TMP}/bin/docker"

PATH="${TMP}/bin:${PATH}" DOCKER_LOG="${TMP}/docker.log" \
    "${ONLINE}/materialize-base-images.sh" \
    --baseline "${TMP}/baseline/versions/base.yaml" --index "${TMP}/index.json" \
    --offline-root "${TMP}/offline" > "${TMP}/out" 2>&1
rc=$?
chk "materializer 退出码" "0" "${rc}"
[ -s "${TMP}/offline/test/demo-v1.tar" ] || { echo "  FAIL 未生成 tar"; fail=1; }
grep -q '^docker tag .*demo@sha256:1111.* registry.test/demo:v1$' "${TMP}/docker.log" \
    || { echo "  FAIL save 前未把 digest 引用 tag 成 repo_tag"; fail=1; }
grep -q '^docker save registry.test/demo:v1 -o ' "${TMP}/docker.log" \
    || { echo "  FAIL save 未使用 repo_tag"; fail=1; }
chk "归档 RepoTags" "['registry.test/demo:v1']" \
    "$(python3 -I - "${TMP}/offline/test/demo-v1.tar" <<'PY'
import json, sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    print(json.load(t.extractfile("manifest.json"))[0].get("RepoTags"))
PY
)"
grep -q 'docker-save fallback' "${TMP}/out" || { echo "  FAIL 未走兜底分支"; fail=1; }

echo "---------------------------------------------"
if [ "${fail}" = "0" ]; then echo "✅ test-materialize-docker-fallback: 全部通过"; else echo "❌ test-materialize-docker-fallback: 有失败"; fi
exit "${fail}"
