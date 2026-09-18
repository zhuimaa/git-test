#!/usr/bin/env bash

set -euo pipefail

# 本脚本完全自包含：不依赖 common.sh、不依赖项目内任何文件/配置，可单独拷贝到任意节点执行。
DEFAULT_OUTPUT_DIR="."

log() {
  echo "[collect-images] $*"
}

die() {
  echo "[collect-images][ERROR] $*" >&2
  exit 1
}

# Ctrl+C (SIGINT) 立即中断整个脚本，而不是只打断当前导出后继续下一个镜像。
# 若脚本正阻塞在 sudo/ctr 导出上，ctr 收到 SIGINT 会很快退出，随后本 trap 即触发。
interrupt_handler() {
  printf '\n[collect-images] 收到 Ctrl+C，立即退出\n' >&2
  exit 130
}
trap interrupt_handler INT

ensure_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

# ---- 结构化输出辅助 ----
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# 输出重定向到文件/管道时关闭颜色，便于 grep 与日志归档
if [ ! -t 1 ]; then
  GREEN=''; RED=''; YELLOW=''; CYAN=''; BOLD=''; RESET=''
fi

# 绿色对勾 / 红色叉 / 黄色感叹
ok_mark()  { printf '%b✓%b' "$GREEN" "$RESET"; }
fail_mark(){ printf '%b✗%b' "$RED" "$RESET"; }
warn_mark(){ printf '%b!%b' "$YELLOW" "$RESET"; }

# 进度指示: 已处理数 / 总数
progress() {
  printf '  %b[%s/%s]%b ' "$CYAN" "$1" "$2" "$RESET"
}

# 采集「集群上正在运行的 Pod」用到的镜像并导出为 tar，供离线导入使用。
# 不依赖 env/igpt-values.yaml、不依赖 projects 内任何脚本，可在仅装有 k3s/ctr + kubectl 的节点直接执行。

OUTPUT_DIR=""
NAMESPACE=""
NAMESPACE_SET=0
ALL_PODS=0
DRY_RUN=0
FAIL_FAST=0
INCLUDE_INIT=0
RUNTIME_PLATFORM=""
K3S_DATA_DIR=""
DEPLOYMENTS=()

usage() {
  cat <<'EOF'
用法: bash collect_images.sh [选项]

从当前节点所在 k3s/k8s 集群中，采集「正在运行的 Pod」所用镜像并导出为 *.tar，
产物为离线的 ctr 镜像包（ctr -n k8s.io images import 可直接导入），用于制作版本包。

选项:
  --namespace NS       【必填】采集的命名空间
  --deployment NAME    只采集指定 Deployment 的镜像（可重复指定多个，默认采整个命名空间）
  --output-dir DIR     导出目录（默认: 当前目录 .）
  --all-pods           采集所有 Pod 声明镜像（含非 running），默认只采 running 容器
  --with-init          采集 initContainer 镜像（默认不采集）
  --dry-run            只打印将采集的镜像清单与文件名，不实际导出
  --fail-fast          任一镜像导出失败即退出（默认记录后继续）
  --runtime-platform P 运行时 k3s | k8s（默认自动探测：k3s 优先，否则 ctr）
  --k3s-data-dir DIR   k3s 数据目录（默认从 config.yaml / systemd 解析）
  -h, --help           显示本帮助

说明:
  本脚本不读取任何环境变量，也不引用任何外部脚本/配置；运行时与 k3s 数据目录
  均由命令行选项指定或自动探测。
  镜像存放在各节点本地 containerd，需在「每个可能运行 Pod 的节点」分别执行本脚本，
  再把各节点产出的 *.tar 汇总到版本包。脚本会生成 manifest.txt 记录节点↔镜像。
  导出文件命名规则: <deployment名>_<tag名>.tar
  例: deployment=data-query-system, image=docker.io/library/data-query-system:1.0.0
      -> data-query-system_1.0.0.tar（镜像无 tag 时 tag 部分为 无tag）
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --deployment)
      [ $# -ge 2 ] || die "--deployment 需要一个参数"
      DEPLOYMENTS+=("$2")
      shift 2
      ;;
    --output-dir)
      [ $# -ge 2 ] || die "--output-dir 需要一个参数"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --namespace)
      [ $# -ge 2 ] || die "--namespace 需要一个参数"
      NAMESPACE="$2"
      NAMESPACE_SET=1
      shift 2
      ;;
    --all-pods)
      ALL_PODS=1
      shift
      ;;
    --with-init)
      INCLUDE_INIT=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --fail-fast)
      FAIL_FAST=1
      shift
      ;;
    --runtime-platform)
      [ $# -ge 2 ] || die "--runtime-platform 需要一个参数"
      RUNTIME_PLATFORM="$2"
      shift 2
      ;;
    --k3s-data-dir)
      [ $# -ge 2 ] || die "--k3s-data-dir 需要一个参数"
      K3S_DATA_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "未知参数: $1（使用 --help 查看用法）"
      ;;
  esac
done

[ "$NAMESPACE_SET" -eq 1 ] || die "必须通过 --namespace NS 指定命名空间（使用 --help 查看用法）"
[ -n "$NAMESPACE" ] || die "--namespace 不能为空"

OUTPUT_DIR="${OUTPUT_DIR:-$DEFAULT_OUTPUT_DIR}"

resolve_collect_runtime_platform() {
  local p="$RUNTIME_PLATFORM"
  if [ -n "$p" ]; then
    case "$p" in
      k3s | k8s)
        printf '%s\n' "$p"
        return
        ;;
      *)
        die "--runtime-platform 只能是 k3s 或 k8s，当前: $p"
        ;;
    esac
  fi
  if command -v k3s >/dev/null 2>&1; then
    printf '%s\n' "k3s"
    return
  fi
  if command -v ctr >/dev/null 2>&1; then
    printf '%s\n' "k8s"
    return
  fi
  die "无法自动探测运行时：请安装 k3s 或 ctr，或用 --runtime-platform k3s|k8s 指定"
}

resolve_k3s_data_dir() {
  local configured="$K3S_DATA_DIR"
  local config_file="/etc/rancher/k3s/config.yaml"
  local from_config=""
  local from_systemd=""

  if [ -n "$configured" ]; then
    printf '%s\n' "$configured"
    return
  fi

  if [ -f "$config_file" ]; then
    from_config="$(awk '/^[[:space:]]*data-dir:/ {
      sub(/^[[:space:]]*data-dir:[[:space:]]*/, "");
      sub(/#.*/, "");
      gsub(/["\047]/, "");
      gsub(/[[:space:]]+$/, "");
      if (length($0)) print;
      exit
    }' "$config_file" 2>/dev/null | head -n1)"
    if [ -n "$from_config" ]; then
      printf '%s\n' "$from_config"
      return
    fi
  fi

  if command -v systemctl >/dev/null 2>&1; then
    from_systemd="$(systemctl cat k3s-agent.service k3s.service 2>/dev/null \
      | grep -oE -- '--data-dir=[^[:space:]"]+' \
      | head -n1 \
      | cut -d= -f2-)"
    if [ -n "$from_systemd" ]; then
      printf '%s\n' "$from_systemd"
      return
    fi
  fi

  printf '%s\n' "/var/lib/rancher/k3s"
}

RUNTIME_PLATFORM_RESOLVED="$(resolve_collect_runtime_platform)"
ensure_cmd kubectl
ensure_cmd python3

printf '\n  正在读取命名空间 %s 的 Pod/ReplicaSet 信息...\n' "$NAMESPACE"

PODS_JSON_FILE="$(mktemp)"
kubectl get pods -n "$NAMESPACE" -o json > "$PODS_JSON_FILE" \
  || die "读取命名空间 $NAMESPACE 的 Pod 信息失败（请确认 kubectl 可访问集群）"

RS_JSON_FILE="$(mktemp)"
# 文件名需要 Deployment 名，故始终解析 ReplicaSet -> Deployment 归属
kubectl get replicasets -n "$NAMESPACE" -o json > "$RS_JSON_FILE" \
  || die "读取命名空间 $NAMESPACE 的 ReplicaSet 信息失败（请确认 kubectl 可访问集群）"

IMAGE_LIST_FILE="$(mktemp)"
MANIFEST_ROWS_FILE="$(mktemp)"
IMAGE_DEPLOY_FILE="$(mktemp)"
trap 'rm -f "$PODS_JSON_FILE" "$RS_JSON_FILE" "$IMAGE_LIST_FILE" "$MANIFEST_ROWS_FILE" "$IMAGE_DEPLOY_FILE"' EXIT

# 解析 Pod JSON：收集镜像引用，同时生成 manifest 行（节点|命名空间|Pod|容器|镜像）。
# 优先取 Pod spec 声明的镜像名（带 tag），避免 status.image 为 sha256 裸摘要时导出错名；
# running 判定与 imageID 一并记录。
parse_pods() {
  python3 - "$ALL_PODS" "$INCLUDE_INIT" "$PODS_JSON_FILE" "$RS_JSON_FILE" "$IMAGE_LIST_FILE" "$MANIFEST_ROWS_FILE" "$IMAGE_DEPLOY_FILE" "${DEPLOYMENTS[@]:-}" <<'PY'
import json
import sys

all_pods = sys.argv[1] == "1"
include_init = sys.argv[2] == "1"
pods_path = sys.argv[3]
rs_path = sys.argv[4]
list_path = sys.argv[5]
manifest_path = sys.argv[6]
image_deploy_path = sys.argv[7]
want_deployments = set(a for a in sys.argv[8:] if a)

with open(pods_path, encoding="utf-8") as f:
    data = json.load(f)

with open(rs_path, encoding="utf-8") as f:
    rs_data = json.load(f)

# ReplicaSet 名 -> Deployment 名（Pod 的 owner 是 ReplicaSet，需再回溯一层）
rs_owner = {}
for rs in rs_data.get("items", []):
    rs_name = rs.get("metadata", {}).get("name", "")
    for owner in rs.get("metadata", {}).get("ownerReferences", []) or []:
        if owner.get("kind") == "Deployment":
            rs_owner[rs_name] = owner.get("name", "")
            break


def pod_deployment(meta):
    for owner in meta.get("ownerReferences", []) or []:
        kind = owner.get("kind")
        if kind == "ReplicaSet":
            return rs_owner.get(owner.get("name", ""), "")
        if kind == "Deployment":
            return owner.get("name", "")
    return ""
seen = set()
list_lines = []
manifest_lines = []
image_deployments = {}


def add(node, ns, pod, kind, cname, image, image_id, running, deployment):
    if not image:
        return
    manifest_lines.append("\t".join([
        node or "<unknown>", ns, pod, f"{kind}:{cname}",
        image, image_id or "<none>", "running" if running else "declared",
        deployment or "<none>",
    ]))
    if image not in seen:
        seen.add(image)
        list_lines.append(image)
    if image not in image_deployments and deployment:
        image_deployments[image] = deployment


def is_digest_ref(ref):
    # 形如 sha256:... 的裸摘要不是可用的镜像引用名
    if not ref:
        return True
    head = ref.split("@", 1)[0]
    if "@sha256:" in ref:
        return False
    return ":" not in head or head.split(":", 1)[0] == "sha256"


def pick_image(declared, status_image):
    # 优先用 Pod spec 声明的镜像名（带 tag），仅当声明缺失或为裸摘要时才用 status
    if declared and not is_digest_ref(declared):
        return declared
    if status_image and not is_digest_ref(status_image):
        return status_image
    return declared or status_image or ""


def handle_statuses(statuses, node, ns, pod, kind, container_specs, all_pods, deployment):
    by_name = {s.get("name"): s for s in (statuses or [])}
    for spec in container_specs or []:
        name = spec.get("name")
        declared = spec.get("image")
        st = by_name.get(name, {})
        state = st.get("state", {}) or {}
        running = isinstance(state.get("running"), dict)
        image_id = st.get("imageID", "")
        actual = pick_image(declared, st.get("image"))
        if all_pods or running:
            add(node, ns, pod, kind, name, actual, image_id, running, deployment)


for item in data.get("items", []):
    meta = item.get("metadata", {})
    spec = item.get("spec", {})
    status = item.get("status", {})
    ns = meta.get("namespace", "")
    pod = meta.get("name", "")
    node = spec.get("nodeName", "")

    deployment = pod_deployment(meta)
    if want_deployments and deployment not in want_deployments:
        continue

    if include_init:
        handle_statuses(status.get("initContainerStatuses"), node, ns, pod, "init",
                        spec.get("initContainers"), all_pods, deployment)
    handle_statuses(status.get("containerStatuses"), node, ns, pod, "app",
                    spec.get("containers"), all_pods, deployment)
    handle_statuses(status.get("ephemeralContainerStatuses"), node, ns, pod, "ephemeral",
                    spec.get("ephemeralContainers"), all_pods, deployment)

with open(list_path, "w", encoding="utf-8") as f:
    for line in list_lines:
        f.write(line + "\n")

with open(manifest_path, "w", encoding="utf-8") as f:
    for line in manifest_lines:
        f.write(line + "\n")

with open(image_deploy_path, "w", encoding="utf-8") as f:
    for image, deployment in image_deployments.items():
        f.write(image + "\t" + deployment + "\n")
PY
}

parse_pods

awk -F'\t' '{print $5}' "$MANIFEST_ROWS_FILE" | sort -u > "$IMAGE_LIST_FILE"

IMAGE_COUNT="$(grep -c . "$IMAGE_LIST_FILE" 2>/dev/null || true)"
IMAGE_COUNT="${IMAGE_COUNT:-0}"

DEPLOY_DISPLAY="$([ ${#DEPLOYMENTS[@]} -eq 0 ] && echo '<全部>' || printf '%s ' "${DEPLOYMENTS[@]}")"
DEPLOY_DISPLAY="${DEPLOY_DISPLAY% }"
NODE_NAME="$(hostname)"

if [ "$IMAGE_COUNT" -eq 0 ]; then
  die "未发现任何待采集镜像，请确认集群中有正在运行的 Pod，或使用 --all-pods"
fi

# 一行概览
{
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '%b[预览]%b 命名空间 %s · %s 个镜像（不导出）\n' "$CYAN" "$RESET" "$NAMESPACE" "$IMAGE_COUNT"
  else
    printf '%b[导出]%b 命名空间 %s · %s 个镜像 → %s\n' "$CYAN" "$RESET" "$NAMESPACE" "$IMAGE_COUNT" "$OUTPUT_DIR"
  fi
  printf '        节点 %s · 运行时 %s · Deployment %s\n' "$NODE_NAME" "$RUNTIME_PLATFORM_RESOLVED" "$DEPLOY_DISPLAY"
}

# tar 文件名: <deployment名>_<tag名>.tar
# 例: deployment=data-query-system, image=docker.io/library/data-query-system:1.0.0
#     → data-query-system_1.0.0.tar
# 镜像无 tag 时 tag 部分用 literally "无tag"。
tar_name_for_ref() {
  local deployment="$1" ref="$2"
  printf '%s\n%s' "$deployment" "$ref" | python3 -c '
import re, sys

lines = sys.stdin.read().split("\n", 1)
deployment = lines[0].strip() if lines else ""
ref = lines[1].strip() if len(lines) > 1 else ""

def sanitize(s):
    return re.sub(r"[^A-Za-z0-9._-]+", "-", s).strip("-")

name = ref
if "@" in ref:
    # @digest 引用没有 tag
    name = ref.partition("@")[0]

# 短名: 去掉仓库前缀(如 docker.io/library/)，形如 zte-icenter-msg-verui:v1.0.0
short_name = name.rsplit("/", 1)[-1]
tag = ""
if ":" in short_name:
    short_name, _, tag = short_name.rpartition(":")

# 服务名优先取 Deployment 名，取不到则用镜像短名
base_name = deployment or short_name or "image"
tag = sanitize(tag) or "无tag"
base_name = sanitize(base_name) or "image"
print(base_name + "_" + tag)
'
}

if [ "$RUNTIME_PLATFORM_RESOLVED" = "k3s" ]; then
  K3S_BIN="$(command -v k3s)"
  K3S_DATA_DIR_RESOLVED="$(resolve_k3s_data_dir)"
fi

if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$OUTPUT_DIR" || die "无法创建导出目录: $OUTPUT_DIR"
fi

printf '\n'

export_ref() {
  local r="$1" dest="$2"
  if [ "$RUNTIME_PLATFORM_RESOLVED" = "k3s" ]; then
    sudo K3S_DATA_DIR="$K3S_DATA_DIR_RESOLVED" "$K3S_BIN" ctr -n k8s.io images export "$dest" "$r"
  else
    sudo ctr -n k8s.io images export "$dest" "$r"
  fi
}
ok_count=0
fail_count=0
processed=0
declare -a failed_refs=()
declare -A seen_file_names=()

while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  processed=$((processed + 1))
  # 该引用在 manifest 中记录的 imageID digest（用于本地无 tag 时按摘要导出）
  ref_digest="$(awk -F'\t' -v r="$ref" '$5==r {print $6; exit}' "$MANIFEST_ROWS_FILE" | sed -E 's#^.*@##')"
  case "$ref_digest" in
    sha256:*) ;;
    *) ref_digest="" ;;
  esac
  # 文件名: <deployment名>_<tag名>.tar
  ref_deployment="$(awk -F'\t' -v r="$ref" '$1==r {print $2; exit}' "$IMAGE_DEPLOY_FILE")"
  file_name="$(tar_name_for_ref "$ref_deployment" "$ref").tar"

  # 防止不同引用经命名规则后撞名互相覆盖
  if [ -n "${seen_file_names[$file_name]:-}" ] && [ "${seen_file_names[$file_name]}" != "$ref" ]; then
    file_name="$(tar_name_for_ref "$ref_deployment" "$ref")_$(printf '%s' "$ref" | cksum | cut -d' ' -f1).tar"
  fi
  seen_file_names[$file_name]="$ref"
  target="$OUTPUT_DIR/$file_name"

  if [ "$DRY_RUN" -eq 1 ]; then
    printf '  %s → %s\n' "$ref" "$file_name"
    case "$ref" in
      sha256:* | *@sha256:*)
        printf '  %s\n' "$(warn_mark) 该引用为摘要而非 tag，导入后可能无法按镜像名匹配"
        ;;
    esac
    ok_count=$((ok_count + 1))
    continue
  fi

  if export_ref "$ref" "$target"; then
    printf '  %b[%s/%s]%b %s → %s\n' "$CYAN" "$processed" "$IMAGE_COUNT" "$RESET" "$ref" "$file_name"
    ok_count=$((ok_count + 1))
  elif [ -n "${ref_digest:-}" ] && export_ref "$ref_digest" "$target"; then
    printf '  %b[%s/%s]%b %s → %s (by digest)\n' "$CYAN" "$processed" "$IMAGE_COUNT" "$RESET" "$ref" "$file_name"
    ok_count=$((ok_count + 1))
  else
    fail_count=$((fail_count + 1))
    failed_refs+=("$ref")
    printf '  %b[%s/%s]%b %s → %s\n' "$RED" "$processed" "$IMAGE_COUNT" "$RESET" "$ref" "$file_name"
    [ "$FAIL_FAST" -eq 1 ] && break
  fi
done < "$IMAGE_LIST_FILE"

if [ "$DRY_RUN" -eq 0 ]; then
  MANIFEST_FILE="$OUTPUT_DIR/manifest.txt"
  {
    printf '# node\tnamespace\tpod\tcontainer\timage\timageID\tstate\tdeployment\n'
    cat "$MANIFEST_ROWS_FILE"
  } > "$MANIFEST_FILE"

  SUMMARY_FILE="$OUTPUT_DIR/collect-images-summary.txt"
  {
    printf 'collect time: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'node: %s\n' "$NODE_NAME"
    printf 'runtime platform: %s\n' "$RUNTIME_PLATFORM_RESOLVED"
    printf 'scope: namespace=%s deployments=%s\n' "$NAMESPACE" "$([ ${#DEPLOYMENTS[@]} -eq 0 ] && echo '<all>' || printf '%s,' "${DEPLOYMENTS[@]}")"
    printf 'filter: %s\n' "$([ "$ALL_PODS" -eq 1 ] && echo 'all pods' || echo 'running containers only')"
    printf 'image count: %s\n' "$IMAGE_COUNT"
    printf 'exported ok: %s\n' "$ok_count"
    printf 'exported failed: %s\n' "$fail_count"
    if [ "$fail_count" -gt 0 ]; then
      printf 'failed refs:\n'
      printf '  - %s\n' "${failed_refs[@]}"
    fi
  } > "$SUMMARY_FILE"

  ARTIFACT_MANIFEST="$MANIFEST_FILE"
  ARTIFACT_SUMMARY="$SUMMARY_FILE"
fi

printf '\n'
if [ "$DRY_RUN" -eq 1 ]; then
  printf '%s 共 %s 个镜像（预览模式，未导出）\n' "$(ok_mark)" "$ok_count"
  printf '   确认清单无误后，去掉 --dry-run 再执行\n'
else
  if [ "$fail_count" -eq 0 ]; then
    printf '%s 全部 %s 个镜像导出成功，tar 位于 %s/\n' "$(ok_mark)" "$ok_count" "$OUTPUT_DIR"
  else
    printf '%s 成功 %s 个，失败 %s 个；tar 位于 %s/\n' "$(ok_mark)" "$ok_count" "$fail_count" "$OUTPUT_DIR"
    printf '   失败清单:\n'
    printf '     - %s\n' "${failed_refs[@]}"
  fi
  printf '   导入命令: k3s ctr -n k8s.io images import <tar>\n'
fi
printf '\n'

if [ "$fail_count" -gt 0 ]; then
  exit 1
fi
