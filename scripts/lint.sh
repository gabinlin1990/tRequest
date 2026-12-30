#!/usr/bin/env bash
# 静态检查（零第三方依赖：只用 bash + 系统自带 grep / awk / git；有 ruby 时顺带校验 workflow YAML）。
#
# 用法：bash scripts/lint.sh [--verbose]
#   退出码 0 = 通过（可以带 warning）；1 = 有严重项（明文密钥 / 禁止入库文件 / 危险写法 / 脚本或 YAML 错误）。
#
# 分两档：
#   ✗ 严重（失败）：明文密钥 / 令牌、禁止入库的文件被跟踪、目录里的敏感文件、
#                  Sources 里的 print( / fatalError(（除白名单）、脚本语法 / 可执行位、workflow YAML 解析、
#                  项目模板与仓库 .gitignore 必须含 .trequest/。
#   ! 告警（不失败）：TODO / FIXME / HACK、try! / as! 的数量与位置（当前基线为 0，新增只提示不卡 CI）。
#
# 误报豁免：命中行里带 `lint:allow-secret`（或对应规则的 `lint:allow`）注释即跳过。
set -uo pipefail

cd "$(cd "$(dirname "$0")/.." && pwd)"

VERBOSE=0
for arg in "$@"; do
  case "$arg" in
    --verbose|-v) VERBOSE=1 ;;
    -h|--help)
      sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "lint.sh: 未知参数：${arg}（可用：--verbose）" >&2
      exit 2
      ;;
  esac
done

FAILS=0
WARNS=0

section() { printf '\n==> %s\n' "$*"; }
ok()      { printf '  ✓ %s\n' "$*"; }
fail()    { printf '  ✗ %s\n' "$*"; FAILS=$((FAILS + 1)); }
warn()    { printf '  ! %s\n' "$*"; WARNS=$((WARNS + 1)); }
indent()  { sed 's/^/      /'; }

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "lint.sh 需要在 git 仓库里运行" >&2
  exit 2
fi

# ---------------------------------------------------------------------------
# 1) 明文密钥 / 令牌扫描（只看被 git 跟踪的文件；跳过本脚本自身与二进制）
# ---------------------------------------------------------------------------
section '明文密钥 / 令牌扫描（git 跟踪的文件）'

secret_patterns=(
  '-----BEGIN (RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----'
  '(^|[^A-Za-z0-9_])gh[pousr]_[A-Za-z0-9]{20,}'
  'github_pat_[A-Za-z0-9_]{20,}'
  '(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}'
  'AKIA[0-9A-Z]{16}'
  'xox[baprs]-[A-Za-z0-9-]{10,}'
  'AIza[0-9A-Za-z_-]{35}'
)
secret_labels=(
  '私钥头（PRIVATE KEY 块）'
  'GitHub token（ghp_/gho_/ghu_/ghs_/ghr_）'
  'GitHub fine-grained token（github_pat_）'
  'API key（sk- 长串）'
  'AWS access key（AKIA…）'
  'Slack token（xox…）'
  'Google API key（AIza…）'
)

secret_hits_total=0
for i in "${!secret_patterns[@]}"; do
  pattern="${secret_patterns[$i]}"
  label="${secret_labels[$i]}"
  # git grep 退出码：0 = 有命中，1 = 没命中，>1 = 出错
  hits="$(git grep -nIE -e "$pattern" -- . ':!scripts/lint.sh' 2>/dev/null | grep -v 'lint:allow-secret' || true)"
  if [[ -n "$hits" ]]; then
    count="$(printf '%s\n' "$hits" | wc -l | tr -d ' ')"
    secret_hits_total=$((secret_hits_total + count))
    fail "${label}：${count} 处命中"
    printf '%s\n' "$hits" | head -20 | indent
    [[ "$count" -gt 20 ]] && echo "      …（其余 $((count - 20)) 处省略）"
  fi
done
if [[ "$secret_hits_total" -eq 0 ]]; then
  ok "7 类密钥 / 令牌特征均无命中"
fi

# ---------------------------------------------------------------------------
# 2) 禁止入库 / 不应被 git 跟踪的文件
# ---------------------------------------------------------------------------
section '禁止入库文件（git ls-files / 目录权限）'

tracked_bad=()
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  # .env.example / .env.sample / .env.template 是模板，允许
  case "$f" in
    *.env.example|*.env.sample|*.env.template|.env.example|.env.sample|.env.template) continue ;;
  esac
  tracked_bad+=("$f")
done < <(
  {
    git ls-files | grep -E '(^|/)\.env(\.|$)' || true
    git ls-files | grep -E '(^|/)(secrets|cookies)\.json$' || true
    git ls-files | grep -E '(^|/)\.trequest/' || true
    git ls-files | grep -E '\.(p8|p12|pem|key|mobileprovision|profdata|profraw)$' || true
    git ls-files | grep -E '(^|/)appcast-signing-key$' || true
    git ls-files | grep -E '(^|/)id_(rsa|dsa|ecdsa|ed25519)$' || true
  } | sort -u
)
if [[ "${#tracked_bad[@]}" -gt 0 ]]; then
  fail "有 ${#tracked_bad[@]} 个不该入库的文件被 git 跟踪（.env* / secrets.json / cookies.json / .trequest/ / 证书私钥 / profdata）"
  printf '%s\n' "${tracked_bad[@]}" | indent
else
  ok "没有被跟踪的 .env / secrets.json / cookies.json / .trequest/ / 证书私钥 / profdata"
fi

# 工作区里出现过的敏感文件（仅提示：未跟踪的不算失败，但要确认没被 git add）
local_sensitive=()
for candidate in .trequest secrets.json cookies.json .env; do
  if [[ -e "$candidate" ]]; then
    if git ls-files --error-unmatch "$candidate" >/dev/null 2>&1 \
      || [[ -n "$(git ls-files "$candidate")" ]]; then
      : # 已在上面失败，不重复报
    else
      local_sensitive+=("$candidate")
    fi
  fi
done
if [[ "${#local_sensitive[@]}" -gt 0 ]]; then
  warn "工作区有敏感文件（未跟踪，正常；提交前别 git add -f）：${local_sensitive[*]}"
fi

# appcast 签名私钥必须只在本机（~/.config/trequest/appcast-signing-key）
if [[ -e "$HOME/.config/trequest/appcast-signing-key" ]]; then
  ok "appcast 签名私钥在本机 ~/.config/trequest（不在仓库内）"
fi

# ---------------------------------------------------------------------------
# 3) 项目 .gitignore 约定（仓库根 + 生成的项目模板）
# ---------------------------------------------------------------------------
section '.gitignore 约定（.trequest/ 必须被忽略）'

if grep -qxE '\.trequest/?' .gitignore; then
  ok "仓库根 .gitignore 含 .trequest/"
else
  fail "仓库根 .gitignore 缺 .trequest/ 规则"
fi

template_file="Sources/TRequestCore/Store/ProjectTemplates.swift"
if grep -q '"\.trequest/"' "$template_file"; then
  ok "ProjectTemplates.swift 的默认 .gitignore 含 \".trequest/\""
else
  fail "$template_file 里找不到 \".trequest/\"（新项目默认 .gitignore 会漏掉忽略规则）"
fi

# ---------------------------------------------------------------------------
# 4) Sources/ 里的禁用写法：print( / fatalError(
# ---------------------------------------------------------------------------
section 'Sources/ 禁用写法（print / fatalError）'

# 4a) print(：只允许 --self-test 的无界面输出与代码生成模板里的字符串字面量
print_raw="$(grep -rnE '(^|[^A-Za-z0-9_])print\(' Sources --include='*.swift' 2>/dev/null || true)"
print_bad=""
print_bad_count=0
if [[ -n "$print_raw" ]]; then
  while IFS= read -r hit; do
    [[ -z "$hit" ]] && continue
    file="${hit%%:*}"
    rest="${hit#*:}"
    text="${rest#*:}"
    trimmed="$(printf '%s' "$text" | sed -e 's/^[[:space:]]*//')"
    case "$trimmed" in
      //*) continue ;;                                                            # 注释行
    esac
    [[ "$trimmed" == *"lint:allow-print"* ]] && continue
    # 代码生成器里生成给用户的示例代码（Swift / Python 字符串模板，不是本程序在打印）
    [[ "$trimmed" == 'lines.append("'* ]] && continue
    # --self-test 的无界面输出（docs/ARCHITECTURE.md：只连 127.0.0.1、不弹窗）
    [[ "$file" == "Sources/TRequestApp/SelfTestEntry.swift" && "$trimmed" == "print(line)" ]] && continue
    [[ "$trimmed" == *"Swift.print(\$0)"* ]] && continue
    print_bad+="    ${hit}"$'\n'
    print_bad_count=$((print_bad_count + 1))
  done <<< "$print_raw"
fi
if [[ "$print_bad_count" -gt 0 ]]; then
  fail "Sources/ 有 ${print_bad_count} 处未豁免的 print(（GUI / Core 应该走界面状态或注入的输出闭包）"
  printf '%s' "$print_bad" | head -20
else
  ok "Sources/ 无未豁免的 print(（--self-test 输出与代码生成模板已豁免）"
fi

# 4b) fatalError(：只允许放在 init(coder:) / init?(coder:) 里（Storyboard / NSCoder 不可用初始化）
fatal_raw="$(grep -rnE 'fatalError\(' Sources --include='*.swift' 2>/dev/null || true)"
fatal_bad=""
fatal_bad_count=0
if [[ -n "$fatal_raw" ]]; then
  while IFS= read -r hit; do
    [[ -z "$hit" ]] && continue
    file="${hit%%:*}"
    rest="${hit#*:}"
    lineno="${rest%%:*}"
    text="${rest#*:}"
    trimmed="$(printf '%s' "$text" | sed -e 's/^[[:space:]]*//')"
    case "$trimmed" in
      //*) continue ;;
    esac
    [[ "$trimmed" == *"lint:allow-fatal"* ]] && continue
    context="$(sed -n "$((lineno > 3 ? lineno - 3 : 1)),$((lineno))p" "$file" 2>/dev/null || true)"
    if grep -qE 'init\??\(coder:' <<<"$context"; then
      continue
    fi
    fatal_bad+="    ${hit}"$'\n'
    fatal_bad_count=$((fatal_bad_count + 1))
  done <<< "$fatal_raw"
fi
if [[ "$fatal_bad_count" -gt 0 ]]; then
  fail "Sources/ 有 ${fatal_bad_count} 处 init(coder:) 之外的 fatalError("
  printf '%s' "$fatal_bad" | head -20
else
  ok "Sources/ 无未豁免的 fatalError(（仅 init(coder:) 允许）"
fi

# ---------------------------------------------------------------------------
# 5) 风格告警（不失败）：TODO / FIXME / HACK、try! / as!
# ---------------------------------------------------------------------------
section '风格告警（不失败）'

todo_raw="$(grep -rnE '(TODO|FIXME|HACK)' Sources Tests --include='*.swift' 2>/dev/null || true)"
todo_count="$(printf '%s' "$todo_raw" | grep -c . || true)"
if [[ "$todo_count" -gt 0 ]]; then
  warn "TODO / FIXME / HACK：${todo_count} 处"
  printf '%s\n' "$todo_raw" | head -10 | indent
else
  ok "TODO / FIXME / HACK：0 处"
fi

force_raw="$(grep -rnE '(^|[^A-Za-z0-9_])try!|(^|[^A-Za-z0-9_])as!' Sources --include='*.swift' 2>/dev/null | grep -v '^[^:]*:[0-9]*:[[:space:]]*//' || true)"
force_count="$(printf '%s' "$force_raw" | grep -c . || true)"
if [[ "$force_count" -gt 0 ]]; then
  warn "try! / as!：${force_count} 处（基线 0；新增请确认不会崩）"
  printf '%s\n' "$force_raw" | head -10 | indent
else
  ok "try! / as!：0 处"
fi

# ---------------------------------------------------------------------------
# 6) 脚本自身：bash 语法 + 可执行位
# ---------------------------------------------------------------------------
section 'scripts/*.sh 语法与可执行位'

sh_count=0
for script in scripts/*.sh; do
  [[ -f "$script" ]] || continue
  sh_count=$((sh_count + 1))
  if ! bash -n "$script" 2>/tmp/trequest-lint-bashn.$$; then
    fail "bash -n 语法错误：$script"
    sed 's/^/      /' /tmp/trequest-lint-bashn.$$
  fi
  if [[ ! -x "$script" ]]; then
    fail "缺可执行位：${script}（chmod +x）"
  fi
done
rm -f /tmp/trequest-lint-bashn.$$
[[ "$sh_count" -gt 0 ]] && ok "${sh_count} 个 scripts/*.sh：bash -n 通过、都有可执行位"

# ---------------------------------------------------------------------------
# 7) GitHub Actions workflow：YAML 可解析 + 关键字段
# ---------------------------------------------------------------------------
section '.github/workflows/*.yml'

if [[ -d .github/workflows ]]; then
  yml_count=0
  for yml in .github/workflows/*.yml .github/workflows/*.yaml; do
    [[ -f "$yml" ]] || continue
    yml_count=$((yml_count + 1))
    if command -v ruby >/dev/null 2>&1 && ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$yml" >/dev/null 2>&1; then
      if grep -qE '^[[:space:]]*run:' "$yml"; then
        ok "${yml}：YAML 可解析（ruby -ryaml）"
      else
        fail "${yml}：缺少 run: 步骤"
      fi
    elif command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
      if python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' "$yml" >/dev/null 2>&1; then
        ok "${yml}：YAML 可解析（python yaml）"
      else
        fail "${yml}：YAML 解析失败"
      fi
    else
      warn "${yml}：本机没有 ruby/python3+yaml，跳过 YAML 解析校验"
    fi
    # 简单安全检查：workflow 里不能出现硬编码令牌特征
    if grep -nE '(ghp_|github_pat_)[A-Za-z0-9_]{20,}' "$yml" >/dev/null 2>&1; then
      fail "$yml 里疑似硬编码令牌"
    fi
  done
  [[ "$yml_count" -eq 0 ]] && warn ".github/workflows 里没有 yml 文件"
else
  warn "没有 .github/workflows 目录（CI 未接入？）"
fi

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
printf '\n==> 汇总：严重失败 %d 项，告警 %d 项\n' "$FAILS" "$WARNS"
if [[ "$FAILS" -gt 0 ]]; then
  echo '==> lint 失败' >&2
  exit 1
fi
echo '==> lint 通过'
