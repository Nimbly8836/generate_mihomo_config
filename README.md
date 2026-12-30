# Mihomo 配置生成器（自托管订阅转换与模板托管）

> 把你的**机场订阅**、**自建节点**、**WireGuard 内网**和**自定义规则**，一键套用成高可用的 **Mihomo（Clash Meta）** 配置模板，支持直接下载或托管为**加密固定订阅链接**（模板升级后可一键同步，客户端链接不变）。

适合想要**自托管订阅转换**、不想把机场订阅/自建节点明文交给第三方转换后端，同时又希望长期维护一套干净、现代的 Mihomo 分流与 DNS 模板的用户。

## 核心特性

- **订阅转换与多源融合**：支持粘贴多条 Clash/Mihomo 订阅链接（自动前缀、同名聚合），并可混入静态自建节点、按需归类到指定策略组，支持**主机场 + 备用线路自动故障转移（Failover）**。
- **现代分流与 AI / DNS 方案**：
  - 提供「简洁 / 精细」两种策略组视图与面板隐藏分组（`hidden_groups`），内置完整 AI 服务分流（OpenAI / Claude / Gemini / Copilot / xAI / Cursor 等）。
  - 默认国内外智能 DNS 分流（无污染、私有域名防泄露），支持 **保留 IPv6 仅让 AI / Google 强制走 IPv4**（`ai_ipv4_only`），以及绕过 53 端口封锁或公网 DNS 全阻断的三种 `dns_mode`（`default` / `doh_ip` / `system`）。
  - 一键生成 **WireGuard 内网分流**与自定义外部规则集（MRS / YAML / Text）。
- **开箱即用的 Web 工作台（零外链 CDN）**：
  - 表单向导 + 内置 **Monaco YAML 编辑器**（实时校验、自动补全、报错跳转、左侧可拖动参考示例）+ 同源高亮配置预览。
  - **加密订阅托管**：配置与源 YAML 在服务端使用 SQLite + 加密落盘，通过 64 位恢复码跨设备同步；模板更新后在「我的订阅」中可一键**全部同步新模板**，原有订阅链接与面板密码不变。
  - 同时保留纯命令行模式（不依赖 SQLite），适合自动化脚本或 CI 渲染。

## 快速开始

### 在线直接使用（GitHub Pages · 纯本地运行）

👉 **在线体验地址：<https://nimbly8836.github.io/generate_mihomo_config/>**

- **数据仅保留在你的浏览器本地**：GitHub Pages 版本通过浏览器内 WebAssembly（Ruby WASM）直接运行本仓库同款生成逻辑与模板，**你的订阅链接、节点信息、WireGuard 私钥与生成的配置全程不上传任何服务器**。
- **支持功能**：完整表单填写、Monaco YAML 编辑器、实时校验、配置生成、高亮预览、复制与下载 `config.yaml`。
- **说明**：纯静态页面无后端数据库，因此**不提供「发布为固定订阅链接 / 我的订阅」托管功能**；如需把配置托管成固定订阅 URL 供 Mihomo 客户端自动更新，请使用下方 Docker 自托管。

### 方式一：Docker Compose 自托管（推荐，支持加密固定订阅链接）

直接使用预构建镜像启动自托管 Web 服务：

```bash
docker compose up -d
# 浏览器打开 http://127.0.0.1:4567
```

对外提供 HTTPS 访问时，可通过环境变量配置反向代理域名 `PUBLIC_BASE_URL=https://your-domain.example`（详见 [compose.yaml](compose.yaml) 与下方「发布订阅与身份恢复」）。

### 方式二：纯命令行订阅转换（无需 SQLite）

将你的订阅链接或节点写入 `config-values.yaml`，用模板渲染出最终的 Mihomo `config.yaml`：

```bash
cp config-values.example.yaml config-values.yaml
ruby generate_mihomo_config.rb --values config-values.yaml --output config.yaml
```

### 方式三：本地直接运行 Web 前端

本地 Web 运行需要 Ruby 3.2+ 和 `sqlite3` gem（固定 2.8.1，SQLite 3.37+）；纯命令行生成器不需要 SQLite：

```bash
gem install --user-install sqlite3 --version 2.8.1 --no-document
ruby web_server.rb
# 浏览器打开 http://127.0.0.1:4567
```

若平台没有预编译 gem，需要 C/C++ 编译工具、make 和 pkg-config；可安装系统 SQLite 开发包后使用
`gem install --user-install sqlite3 --version 2.8.1 --platform ruby --no-document -- --enable-system-libraries`（Debian/Ubuntu：`build-essential pkg-config libsqlite3-dev`）。Docker 已安装绑定和运行库，CI 也安装同一版本。

生成过程使用临时目录，不会覆盖仓库中的 `config-values.yaml` 或其他配置文件。可通过环境变量修改监听地址和端口：

```bash
HOST=127.0.0.1 PORT=4567 ruby web_server.rb
```

## Web 功能说明

前端文件位于 `web/index.html`（全部静态资源、Monaco 编辑器及 IBM Plex 字体均本地打包，不请求外部 CDN），支持表单/YAML 编辑、高亮预览、下载结果及发布/管理配置订阅。
表单模式与 YAML 模式相互独立，不自动转换；表单字段（包括 WG 密钥）不保存到 localStorage。
默认首屏只展开「订阅链接」，其余端口、分流模式、IPv6、IP4P、节点分组、备用线路、WireGuard 和自定义规则统一收在「更多设置（可选）」中按需展开，折叠不会清空已填参数。
生成成功后自动弹出带 YAML 语法高亮与查找功能的只读预览，支持一键复制、下载 `config.yaml` 或直接发布为固定订阅链接。

表单的“更多设置 → 网络与防泄露”中提供 **启用 IPv6** 和 **启用 IP4P（实验功能）** 开关，默认都不勾选；YAML 模式也支持直接写顶层 `ipv6: true`。
启用 `ipv6: true` 会同步生成 `ipv6: true`、`dns.ipv6: true`、`tun.inet6-address: [fdfe:dcba:9876::1/126]`，并在 `tun.route-exclude-address` 中自动排除链路本地（`fe80::/10`）与多播（`ff00::/8`）网段（不排除 `fc00::/18` 的 `fake-ip-range6`）。TUN IPv6 仍需系统/上游支持；不会自动设置 `SKIP_SYSTEM_IPV6_CHECK=1`。如需只开启节点/核心 IPv6 而关闭 DNS IPv6，或自定义地址/排除网段，仍可通过 `config_overrides` 覆写。
启用 IP4P 后生成 `experimental.dialer-ip4p-convert: true`，不自动开启 IPv6 或修改 WG 节点；需要运行配置的 Mihomo 核心支持这个字段。这些开关只影响表单模式，YAML 模式仍以编辑内容为准。

### 国内外 DNS 分流

`dns_split_cn_foreign` 现在默认 **true**（旧版默认 false）。Web“高级配置 → 实验功能”也默认勾选“国内外 DNS 分流”。这是明确的上游分工，不再使用 `fallback` 并发查询、GeoIP 筛选或已废弃的 `fallback-filter.geosite`：

| 用途 | DNS / 查询出口 |
| --- | --- |
| 国内域名（`rule-set:cn`） | 腾讯/阿里 DoH，显式 `#DIRECT` |
| 其他域名的本地真实解析 | Cloudflare / Google DoH，显式 `#proxy` |
| AI（启用 `ai_ipv4_only`） | 同类国外 DoH，经 `#ai`，保留 AAAA / HTTPS 过滤 |
| 代理节点自身域名 | 独立 `proxy-server-nameserver`，国内 DoH `#DIRECT`，不依赖代理 |
| DNS 上游自身域名的启动解析 | `default-nameserver`，223.5.5.5 / 119.29.29.29 |
| DIRECT 出口二次解析 | 国内 `direct-nameserver`；`direct-nameserver-follow-policy: true`，有匹配策略则遵循策略 |
| 私有域名（`rule-set:private`） | 无配置时 `rcode://success` 返回空答案，不外发；请配置真实内网 DNS |

明确填写 `dns_split_cn_foreign: false` 可以恢复国内默认 DNS；独立的节点解析、私有域名保护和 AI 开关仍生效。`respect-rules: false` 是刻意选择：每个 DNS 已显式指定 `#proxy / #ai / #DIRECT`，不依赖 DNS 服务器地址偶然匹配网站规则。国外上游/代理失败时不自动把目标域名发给国内 DNS。上游列表用于冗余，不是按书写顺序逐个尝试的优先队列。

注意：`proxy` 或 `ai` 如果被手动选成 `DIRECT`，相应 DNS 也会跟随直连；不创建隐藏的强制出口。空订阅池默认拒绝，纯直连无节点配置仍遵循原有组选择。Fake-IP 查询可能直接合成地址、支持域名的代理也可能远端解析，所以本表不意味着每次网站访问都发生本地 DNS 查询。

**内网 DNS 需要手动配置**，不能猜测你的路由器或 WG DNS。以下只是示例，请替换为实际地址并确保路由可达；已有 `config_overrides` 时合并，不要重复键：

```yaml
config_overrides:
  dns:
    nameserver-policy:
      "+.office.lan": ["192.168.1.1#DIRECT"]
      # 若你确实有统一内网解析器，也可显式覆盖整个 private 策略：
      # "rule-set:private": ["192.168.1.1#DIRECT"]
```

用户明确填写的策略会排在模板策略之前；未命中的私有域名仍返回空答案。`private` 集合也加入 fake-IP 排除列表，避免返回合成地址。`hosts` / 系统 hosts 仍按核心默认逻辑先处理；`.local` 设备发现涉及 mDNS，普通 DNS 策略不能代替 mDNS。

这是默认行为变更：升级后重新生成并更新订阅，不会自动改写已发布的成品或私人 values。已有 `config_overrides.dns` 依然最高优先，旧的 nameserver-policy / fallback / 列表覆盖可能改变新策略，请检查生成结果。旧私人文件里“默认 false / fallback”的注释也不会自动更新。

纯本地验证（Python 3.10+、Ruby、mihomo，不启用 TUN、不使用私人订阅或公网 DNS）：

```bash
python3 script/check_dns_split_runtime.py
```

脚本检查国内/国外/AI 的实际解析路径、真实 HTTP 代理 CONNECT、节点启动解析、私有域名空答案与自定义内网 DNS、以及代理失败时不回落国内 DNS。公网 DoH 可达性和系统 TUN 接管需在实际环境另行验证；本次运行核心版本为 Mihomo 1.19.34。

### DNS 被阻断环境兼容（`dns_mode`）

部分企业内网、校园网、酒店或严格防火墙会阻断外部明文 DNS（如 `223.5.5.5:53`、`119.29.29.29:53`），甚至连公共 DoH（`223.5.5.5:443`、`doh.pub`、`dns.alidns.com`）一并阻断，导致默认配置中依赖 `default-nameserver` 启动解析的域名型 DoH 全部超时。

可在 `values.yaml` 中设置 `dns_mode`（或在 Web“高级配置 → 网络与防泄露”中选择 **DNS 上游模式**），支持三种模式（默认 `default`）：

| `dns_mode` | 适用场景 | `default-nameserver` | 直连 / 节点 / 国内 DNS | 代理 / AI DNS |
| --- | --- | --- | --- | --- |
| `default`（默认） | 普通网络 | `223.5.5.5` / `119.29.29.29` | `doh.pub` / `dns.alidns.com`（`#DIRECT`） | `1.1.1.1` / `dns.google`（`#proxy` 或 `#ai`） |
| `doh_ip` | 仅阻断 53 端口（UDP/TCP 53 不可达，443 HTTPS 正常） | `1.12.12.12` / `120.53.53.53` / `223.5.5.5` / `223.6.6.6`（IP DoH） | 同左（`#DIRECT`） | `1.1.1.1` / `1.0.0.1` / `8.8.8.8` / `8.8.4.4`（IP DoH，`#proxy` 或 `#ai`） |
| `system` | 阻断所有外部公网 DNS（53 与 443 均不可达），仅放行当前网络的 DHCP / 系统 DNS | `system` | `system` | `1.1.1.1` / `1.0.0.1` / `8.8.8.8` / `8.8.4.4`（IP DoH，`#proxy` 或 `#ai`） |

```yaml
# 仅封锁 53 端口时：全链路改用纯 IP DoH，不发明文 53，也不依赖域名引导
dns_mode: doh_ip

# 封锁所有外部公共 DNS（包括 223.5.5.5 的 53/443）时：直连与引导走系统/DHCP DNS
# dns_mode: system
```

说明与边界：
- `doh_ip` 和 `system` 下，代理侧（`nameserver` 与 `ai_ipv4_only` 策略）均改用纯 IP DoH（`1.1.1.1` / `8.8.8.8`），不依赖 `default-nameserver` 解析 `dns.google`，经代理隧道直出，避免本地防火墙拦截。
- `dns_mode` 可与 `dns_split_cn_foreign`（开/关）和 `ai_ipv4_only` 自由组合；关闭分流（`dns_split_cn_foreign: false`）时，主 `nameserver` 同样跟随对应模式的国内/本地解析器。
- `system` 模式依赖操作系统/DHCP 提供的本地 DNS；在部分 Linux `systemd-resolved`（`/etc/resolv.conf` 指向 `127.0.0.53`）搭配 TUN 的环境下可能出现读取失败或回环。遇到此类情况时，请通过 `config_overrides.dns` 显式指定实际网关/内网 DNS IP（如 `192.168.1.1`）。私有域名保护（`rule-set:private: ["rcode://success"]`）在三种模式下均保持一致，如需解析内网域名同样在 `config_overrides.dns.nameserver-policy` 中补充。

### 保留 IPv6，仅让 AI / Google 域名解析 IPv4

“更多设置 → 网络与防泄露”提供 **AI / Google 网站强制仅走 IPv4**（默认关闭），可以和“启用 IPv6”同时勾选。YAML 写法只需两行顶层字段：

```yaml
ipv6: true
ai_ipv4_only: true
```

此选项复用 `openai_domain / claude_domain / gemini_domain / copilot_domain / ai_domain`、`xai_domain / perplexity_domain / groq_domain / cursor_domain / windsurf_domain / poe_domain / huggingface_domain / meta_ai_domain` 与 Google 域名集（`googlefcm_domain / google_domain / google_cn_domain`），以及模板额外补充的 Gemini 和海外 AI/Agent/API 域名（如 `waa-pa.clients6.google.com`、`aiplatform.googleapis.com`、`openrouter.ai`、`midjourney.com` 等）：

- 用 `nameserver-policy` 为匹配域名指定带 `disable-ipv6=true` 的 DoH，过滤 AAAA；同时设置 `disable-qtype-65=true`，过滤可能包含 `ipv6hint` 的 HTTPS DNS 记录（不是禁用 HTTPS 网站）。使用 Cloudflare / Google DoH，经 `#ai` 查询；不会被国内 DNS 策略或旧版 fallback 抢先。即使关闭普通 DNS 分流，该 AI 专用策略仍经 ai 出站。
- 将同一组 AI / Google 域名加入 blacklist 型 `fake-ip-filter`，使它们走真实 IPv4 解析。仅添加 nameserver-policy 不够：IPv6 fake-IP 合成可能绕过上游 AAAA 过滤。
- 在规则层增加 IPv6 硬拦截（`AND,((IP-CIDR6,::/0,no-resolve),...),REJECT`）促使漏网连接立即回退 IPv4；其中 Google 的 IPv6 拦截置于 `youtube_domain` 之后、`googlefcm_domain` 之前，避免误伤 YouTube。
- 普通域名仍遵循原有 DNS 设置。模板提供 `fake-ip-range6: fc00::/18`，在 `dns.ipv6: true` 时支持普通域名的 IPv6 fake-IP；默认关闭 IPv6 的行为不变。
- 可与 `dns_split_cn_foreign` 和 basic/compat 过滤列表共用，不改 AI 分流策略或代理组选择。开关自身不会自动开启全局 IPv6。

**边界：这是选择性 DNS 解析，不是绝对防漏。** 需要客户端请求经过 Mihomo DNS，AI 规则集成功加载且覆盖目标域名；应用自带 DoH、缓存 IPv6、直连 IPv6 字面地址、未接管的系统 IPv6 流量不受它约束。代理服务器收到域名后仍可能自行选择 IPv6 出站，本机设置不能保证网站最终看到 IPv4。AI 仍应选择经验证可用的稳定出口。

`config_overrides` 保持最高优先级：覆盖相关 `nameserver-policy`、整个 `fake-ip-filter`，或改用 whitelist/rule 型过滤模式，都需要自行保留/适配 AI 排除策略。更换配置后应清理客户端 DNS 缓存并重连应用，不能指望已建立的连接立刻换地址。

需要支持上述参数的 Mihomo 核心，选择性 IPv4 逻辑曾在 1.19.33 验证，本次 DNS 分流重构在 1.19.34 复测。可运行纯本地测试（需要 Python 3.10+、Ruby、mihomo；不使用真实订阅，不启用 TUN）：

```bash
python3 script/check_ai_dns_runtime.py
```

它实际查询生成配置的 DNS，验证五个 AI 规则集的 A/AAAA/HTTPS 记录、普通域名 IPv6，以及开关关闭的对照行为。参考：[Mihomo DNS 参数](https://wiki.metacubex.one/config/dns/)。

### 填写节点订阅

每个订阅只需在一行 URL 输入框中粘贴 Clash 类型的链接；默认一行，用 **添加订阅** 增加来源。展开每行的 **名称与前缀（可选）** 才显示名称和节点前缀。名称留空自动使用稳定的 `provider1 / provider2 / …`，删除其他行不重新编号；同名来源仍按既有逻辑合并。不再要求在 Web 手写 `名称 | URL | 前缀`。

Web 不添加 `age-secret-key` 或其他高级 provider 选项；需要时在 YAML 模式的 `proxy_providers` 中填写，原生字段仍透传给 Mihomo。age 私钥用于 Mihomo 解密节点订阅，不是本网站恢复码或数据库加密密钥，切勿混用或公开分享。

### 把订阅中的节点加入分组

在“节点订阅”下展开 **把订阅节点加入分组**，点击 **添加分组**：

1. 选择 `my_proxy` 等已有目标组，或直接输入一个新组名。
2. 勾选要加入的订阅（支持全选）。同名来源只显示一个勾选项，选中即包含所有同名来源。
3. 生成并导入配置。多个订阅的节点会在目标组中一起显示，无需复制节点或手写 `use`。

可以添加多张分组卡片；同一目标组的选择会合并。移除卡片只取消该分组设置，不删除上方订阅；切换表单 / YAML 模式不会自动互相转换。新组也可作为下方自定义规则或外部规则集的目标。

### 发布订阅与身份恢复

生成成功后，填写配置名称，点击 **发布订阅** 才会把本次预览的完整 Mihomo YAML 和对应的 `values.yaml` 一起保存到服务器；不会重新渲染或更换其中的 Web 密钥。
返回的 `/s/<随机令牌>` 是完整配置订阅，**不是 `proxy-providers` 的节点列表**。把它导入支持完整配置订阅的客户端。
链接持有者可以读取其中的所有密码、订阅地址和 WG 私钥；链接不具备任何管理权限。不要公开分享。

- **我的订阅（独立工作台 Tab）**：当浏览器存在已发布订阅时，顶部自动展示第 3 个主 Tab「我的订阅 (N)」（桌面端左右分栏、手机端顶部胶囊快切），点击任意订阅即可原地编辑源配置并按 `Ctrl/Cmd+S` 或点 **保存更新** 生效，链接保持不变；更新代码或重启新镜像后，可直接点侧栏顶部的 **全部同步新模板**（`↻` 图标按钮，对应 `POST /api/subscriptions/sync-template`）一键按最新模板重新生成所有含源配置的订阅（原链接、名称与已生成面板密码均保持不变，未保存源文件的旧订阅自动跳过，单项失败不影响其他订阅）；重命名、预览/下载成品、另存为新订阅、重置链接与删除收拢在 `⋯` 菜单中。新设备尚无订阅时，可点右上角「恢复订阅」粘贴 64 位恢复码同步。
- 生成预览不会保存修改；发布绑定本次成功生成的源文件和成品，不读取生成后继续修改的表单/编辑器。每份订阅只保留最后一次发布内容，**没有自动保存、草稿箱或历史版本**。
- v2 订阅若未保存源文件，会提示手动补录 `values.yaml` 后重新生成并更新，不会从成品反推源文件。**升级前旧版订阅/恢复码不兼容 v2**，请先离线导出后另行导入发布。
- **更多操作**：重命名、用最新生成配置更新选中订阅、重置链接或删除。重置/删除需确认，旧 URL 立即返回 404；已下载的配置无法远程撤回。
- 首次取得身份时显示恢复码，请在“我的配置订阅 → 身份与恢复码”中复制并离线保管。后端只存恢复码与会话凭据的 SHA-256 摘要，无法再次导出旧码。
- **导入恢复码** 可长期重复使用，同一身份可在多台设备同时登录，恢复不会换码或注销其他设备。当前浏览器已登录该身份时复用现有会话；否则创建独立设备会话。导入后页面显示的是你提交的原码，不是服务器重新导出的秘密。
  粘贴时会自动忽略空格/换行、零宽字符、大小写、全角数字和“恢复码：”之类的前缀，但必须只包含一个完整的 64 位码。提示“格式不正确”说明复制不完整或混入了别的内容；提示“未找到该恢复码”说明它属于不兼容的旧版、已被重置，或当前打开的不是生成该码的同一个服务。
- **重置恢复码** 是唯一使旧恢复码失效的操作；返回的新码仍长期有效，重置不会退出任何已登录设备。需要切换身份时先备份当前身份的恢复码。**恢复码泄露后应立即重置，但这不会撤销攻击者已建立的会话**；当前没有单设备/全部设备退出管理入口，疑似会话泄露需停止服务并由运营者处理数据及相关配置密钥。
- Cookie 和恢复码同时丢失，便无法再管理原订阅；服务没有管理员找回入口。Cookie/服务器会话从创建起最长保留一年（浏览器仍可能提前清除），到期可用恢复码重新登录；恢复码本身没有有效期。

源配置、配置快照、订阅令牌、恢复码不写入 localStorage；仅保留主题和输入模式偏好，也不再读取旧版的 YAML 本地缓存。恢复码只在当前页面内存中显示。刷新页面会丢失未发布的修改；旧版已留下的浏览器缓存可手动清理。
订阅永久保留到主动删除或存储丢失；身份不会自动清理，以免破坏恢复能力。

### YAML 编辑器与参考配置

“编辑配置文件”模式使用本地打包的 Monaco Editor + monaco-yaml：

- **语法高亮**：key、字符串、数字、布尔/null、注释分别着色，配色跟随页面明/暗主题。
- **提示**：悬停 key 显示 Schema 说明和可选值；`Ctrl+Space` 触发补全。编辑器下方列出全部错误/警告，点击即可跳到对应行。
- **精简图标工具栏**：常用操作（全选、复制全部、原生文本/代码高亮切换、放大编辑）以简洁 SVG 图标呈现，悬停即显示中文提示；查找、格式化、折叠/展开、自动换行、复制选中/当前行和查看参考示例收拢在 `⋯` 工具菜单中。
- **手机 / 触屏原生文本模式**：在手机等粗指针触屏设备上自动启用原生 `<textarea>` 文本模式，支持系统长按水滴手柄多选、全选、剪切/复制/粘贴（并兼容内网 HTTP 复制降级），同时保留实时配置校验与点击错误跳转。

校验范围：values 顶层字段使用项目 Schema（未知 key 会警告）；`config_overrides` 使用社区维护的 Clash.Meta/Mihomo Schema，只检查类型和枚举值（如 `tun.stack`），**不会**标出其中的未知 key。配置仍以生成时的校验为准。
切换输入模式不会清空当前页面的编辑内容；生成和编辑都不会自动保存输入。需要保留时，请主动发布或更新配置订阅。

点击标题旁的 **参考配置**，可查看、复制仓库公开的 [`config-values.example.yaml`](config-values.example.yaml)。
示例包含基础设置、订阅、本地节点、IP4P/IPv6 覆盖、WG、自定义分组/规则、外部规则集、测速和 Fake-IP 设置；
WG 等可选示例在注释中，启用时应替换相应空块，而不是保留重复键。
它是填写参考，不是可直接联网的默认配置，请替换 URL、密码和密钥占位符。
打开或复制参考配置不会覆盖编辑区，也不会额外写入 localStorage。

编辑器使用本地打包的 Monaco Editor 0.52.2、monaco-yaml 5.2.0 和 `meta-json-schema` 1.19.32（MIT，见 `web/vendor/monaco/LICENSES.txt` 和 README），运行时不请求 CDN；Node 只用于构建前端资源，不进入运行时镜像。
服务只按固定白名单提供编辑器资源、Schema 和 `/examples/values.yaml`；该路径对应公开示例，不读取私人 values。
不要将个人订阅或密钥写入这个公开示例文件。

### 在表单中添加 WG 节点

点击 **添加 WG 节点**，填写名称、服务器、端口、客户端隧道地址、客户端私钥、服务端公钥和 `allowed-ips` 网段。
支持添加/移除多个节点，以及预共享密钥、MTU、保活秒数、服务器 IPv4/IPv6 解析偏好。
客户端地址不带 CIDR 前缀，IPv4 / IPv6 至少填一个；网段和域名列表每行一项。

分流方式可以选择：

- 按 `allowed-ips` 自动生成网段规则；
- 只为指定的较窄网段生成规则；
- 仅分流域名（生成 `routes: []`，必须填写域名）。

名称为 `office` 时生成 `wg_office_node` 和 `wg_office`，默认只处理内网规则，失败不自动回落直连。`final` 会列出该组供手动选择，但不会默认选中，也不会自动加入 `proxy` / `all_nodes`。
不会自动建立隧道、配置内网 DNS 或启用 IPv6；高级参数仍可使用 YAML 模式。

### 手写规则和外部规则集

- **直接代理到 proxy / 直接连接到 DIRECT**：每行只写 `类型,匹配值`，如 `DOMAIN-SUFFIX,example.com`。不要写 URL、目标策略或 `no-resolve`；完整/逻辑规则请使用 YAML 的 `local_rules`。
- **插入已有组或新建组**：每行写 `组名: 类型,匹配值`。已有组复用，不存在的名称自动建组，默认跟随 `proxy`，提供地区组和 `DIRECT` 选项。
  simple 模式下显式创建 `telegram` 等同名自定义组，不会同时启用 detailed 的内置服务规则。
- **外部规则集**：点击添加，填写唯一名称、规则文件直链、`behavior`、`format` 和目标组。要让整个外部列表走普通代理，将目标组填为 `proxy`；无需另外手写 `RULE-SET`。
  支持多个来源和可选 `no-resolve`；目标组输入框提供当前内置组、WG 组及 `DIRECT` / `REJECT` 建议，也可填写新组名。

外部规则源必须是 Clash/Mihomo 规则文件，不是订阅节点或 GitHub 网页地址。
`domain` 为域名列表，`ipcidr` 为网段列表，`classical` 为带规则类型但不带策略的列表；
`yaml` 文件需带 `payload`，`text` 为逐行文本，`mrs` 为二进制文件且不能配合 `classical`。
例如填写 `custom_media`、`https://example.com/media.mrs`、`domain`、`mrs`、`media`。
URL 只是占位示例，请替换为可信来源；Web 只生成配置，不下载或验证来源内容。
默认由 Mihomo 使用配置时通过 `DIRECT` 下载，每 24 小时更新。
手写规则和 WG 规则优先于外部规则集；不同来源冲突时先匹配排在前面的规则。

### Docker / Docker Compose

镜像只运行 Web 生成器及 REST API，不包含或运行 Mihomo，不建立 WG 隧道，也不需要特权模式、TUN 设备或宿主机网络。
镜像默认监听容器内 `0.0.0.0:4567`，以非 root 用户（UID/GID `10001`）运行。

仓库提供 [`compose.yaml`](compose.yaml)，默认镜像为：

```text
ghcr.io/nimbly8836/generate_mihomo_config:latest
```

**首次使用远程镜像前，需要先将 Docker/workflow 文件推送到 GitHub，并等待 Actions 成功发布。**
若 GHCR 包是私有的，需要先登录，或由维护者将该包的可见性设置为 Public。

```bash
# 在 compose.yaml 所在目录执行；需要 Docker Compose v2+
docker compose pull
docker compose up -d --wait

# 浏览器打开 http://127.0.0.1:4567
docker compose ps
docker compose logs -f web

# 更新镜像
docker compose pull
docker compose up -d --wait

# 停止
docker compose down
```

Compose 默认只发布到宿主机的 `127.0.0.1`，并使用只读根文件系统、64 MiB `/tmp` 临时内存目录、
禁用额外 Linux capabilities。订阅通过命名卷 `subscription-data` 持久化到 `/data`（UID/GID 10001，目录 0700、文件 0600）。无需挂载私人配置或源代码。
`docker compose down` 保留数据；**`down -v` 会删除订阅与管理身份**。绑定挂载时须事先设置对应权限。
可以通过环境变量（或 Compose 同目录的 `.env`）设置：

| 变量 | 默认值 | 用途 |
| --- | --- | --- |
| `MIHOMO_WEB_IMAGE` | 上述 GHCR 镜像的 `latest` | 切换版本、本地镜像或 fork 的镜像地址 |
| `WEB_BIND_ADDRESS` | `127.0.0.1` | 宿主机绑定地址 |
| `WEB_PORT` | `4567` | 宿主机端口；容器内仍为 4567 |
| `PUBLIC_BASE_URL` | `http://127.0.0.1:${WEB_PORT:-4567}` | 网站唯一规范 origin；部署时明确设置为 `https://你的域名`，不含路径 |

原生 Ruby 运行还支持 `DATA_DIR`（默认仓库下已忽略的 `./data`）；镜像与 Compose 固定使用 `/data`。
原生 `PUBLIC_BASE_URL` 默认 `http://127.0.0.1:$PORT`。只能使用 HTTPS 或 loopback HTTP origin（127.0.0.1、localhost、[::1]）；浏览器访问地址必须与其一致。

例如 `WEB_PORT=8080 docker compose up -d --wait`，随后访问 `http://127.0.0.1:8080`。
**公网部署必须使用 HTTPS 反向代理，并明确设置 `PUBLIC_BASE_URL`。** HTTP 仅用于绑定 loopback 的本地开发，不要通过 `WEB_BIND_ADDRESS=0.0.0.0` 将 HTTP 服务公开。
代理须保留规范 `Host`；服务不信任 `X-Forwarded-*` 生成 URL、决定 Cookie 安全属性或识别客户端 IP。
HTTPS origin 会设置 `Secure; HttpOnly; SameSite=Strict` Cookie，本地 HTTP 不设置 Secure。
管理写请求要求相同 Origin、规范 Host、JSON 和 `X-Mihomo-Request: 1`；没有开放 CORS。
表单里的“面板 API 密钥”是生成的 Mihomo 配置密钥（`secret`），不是这个生成器网站的登录密码。

旧 `/api/v1/configs` 创建结果仍只保存在内存中（最多最近 32 份），重启或淘汰后下载 URL 失效；新的 `/s/` 订阅在重启后保留。
源配置可能包含密码、订阅地址及 WG 私钥；只有所属身份可经管理 API 读取，在 v2 数据库中与成品一起加密保存（详见下节威胁模型）。不要在共享浏览器上保留管理身份，旧版遗留的本地输入缓存请自行清理。

#### 存储、安全与运行限制

持久化使用 **`DATA_DIR/subscriptions.v2.sqlite3`**，稳定初始化标记为 `subscriptions.v2.lock`。身份、设备会话与订阅按行存储；恢复码、会话令牌、只读订阅令牌仅以 SHA-256 摘要建立查询索引。订阅令牌的可导出副本、配置名称、完整成品和源文件均加密保存，数据库中没有明文解密密钥，也不使用存于环境变量/同目录文件的服务器总密码。

**加密机制与权限边界**（实现：`lib/subscription_crypto.rb`，使用 Ruby OpenSSL，不自造加密算法）：

- 每个身份生成独立随机 256-bit 数据密钥，分别用恢复码和每台设备的随机令牌经 HKDF-SHA256 派生的密钥封装。数据库只保存密钥密文；请求携带原始凭据时才能解开。恢复码不是用户自选密码，不适用于低熵密码。
- 成品每次写入使用独立随机内容密钥；该密钥分别由身份密钥与公开订阅令牌保护。公开令牌只能读取成品，不能解开身份密钥、配置名称或源文件。令牌的可导出副本也在身份密钥保护的元数据内。
- 配置、源文件、元数据和封装密钥使用 AES-256-GCM，随机 96-bit nonce、128-bit 认证标签；用途、身份与条目绑定到 AAD。密文被修改/跨条目替换会拒绝解密，不降级成明文读取。更新保留 URL，重置 URL 同时更换内容密钥并作废旧 URL。
- 重置恢复码只更换其密钥封装，不撤销现有设备会话；如果攻击者已经获得有效会话或已经解开的密钥，单独重置恢复码不足以撤销该访问。旧备份、已下载内容及已泄露密钥也无法远程撤回。
- 恢复码和 Cookie 都丢失时无法恢复管理权限/源文件，管理员也没有找回入口；仍持有只读订阅链接的人可读取已发布成品。这是保持 Mihomo 自动更新所必需的独立授权。

**这只是数据库泄露保护，不是端到端加密或“第三方运营者无法读取”。** 生成、发布、恢复和订阅读取时，服务仍在内存中处理明文。生成器仍使用短期明文临时文件，正常结束会删除；Compose 的 `/tmp` 为 tmpfs，原生运行如有要求请自行把 `TMPDIR` 指向受控内存盘。进程内存、swap、崩溃转储、抓包、被篡改的网页及代理访问日志均不在数据库加密的保护范围内。公网部署必须使用 HTTPS，禁记请求体、Cookie、恢复码及 `/s/*` 路径。

写操作使用 SQLite `BEGIN IMMEDIATE` 事务（含密文字节容量检查），读操作使用一致性事务；启用外键、`synchronous=FULL`、DELETE 回滚日志和 `secure_delete`。新数据库与其正常回滚日志只接收密文，不保留历史内容。请使用支持 SQLite 锁、flock/原子 rename/fsync 的本地持久卷，单实例部署。数据库损坏、初始化后丢失、被替换或不可写时失败，不会静默重建。停止服务后备份/恢复整个目录（包括 v2 锁标记和可能存在的回滚日志），不要在线替换数据库或手工清除标记。

**不兼容旧版 Key / 会话 / 链接，且不自动迁移。** 升级前应在旧服务中导出需要保留的源文件和配置、离线妥善保存，再按需在 v2 创建新身份和重新发布。启动 v2 时仅提示旧 `subscriptions.sqlite3` / `subscriptions.json` 的存在，不读取、修改或删除其内容；旧 `subscriptions.lock` 也保持原样。旧文件、JSON、备份和文件系统快照仍可能含明文秘密，必须另行保护和处理，不能因为新库加密就认为它们也已加密。旧用户升级后看见空列表是有意的版本隔离，不是自动恢复失败。

初始化标记先于新数据库安装持久化，防止丢库后意外重建；若恰在两者之间断电，服务拒绝启动。需停机恢复完整备份，或由运营者核验 `.subscriptions-v2-*.sqlite3` 临时文件后离线恢复为正式 v2 数据库。恢复任何旧的 v2 备份可能回滚撤销状态；没有外部可信状态时，数据库加密不能防止整库回滚。

固定限制（见 `lib/subscription_store.rb` / `lib/web_security.rb`）：1000 个身份，每身份一个长期恢复码、多个独立设备会话；每身份 20 个订阅、全局 1000 个；单份成品与源文件各 512 KiB、名称 1–80 字符、逻辑数据 32 MiB（按密文和封装密钥的每行 JSON 等价字节数记账，含 Base64 膨胀及元数据开销；SQLite 页、索引、回滚日志和旧备份另占磁盘空间，不受此逻辑上限约束）；请求体 1 MiB、请求头 16 KiB，读/写连接各 5 秒。
超限拒绝且不改动原订阅/恢复码/设备会话；身份容量满后需运营者规划备份/迁移，不会自动删除旧用户。
设备数量没有任意的小额上限，也不驱逐旧设备；新增会话受同一 32 MiB 事务容量及请求限速约束。每次创建会话时按索引清除过期会话，未过期会话不被清理；当前身份的有效会话复用不占新增空间。大量未到期会话仍可能耗尽容量，运营者需监测并规划存储；恢复码从不过期。
内置固定分钟窗口限速：直接 TCP 对端 120 请求/分钟、全局 1200 请求/分钟；限速表最多 1024 项，每分钟清空。反向代理后所有用户共享代理 IP 配额，重启也会清空限速窗口。
这是小型串行 Ruby TCP 服务，**不是生产级 DDoS 防护**。匿名发布天然可能被滥用或占满容量。
反向代理还应设置连接数、请求/生成频率、请求体大小、读写与上游超时，并按真实客户端地址限流（仅在代理层信任自己的转发链）；不要将后端端口直接公开。
关闭或脱敏 `/s/*` 的访问日志，也不要记录 Cookie、恢复请求体或配置。服务自身不记录请求路径、令牌或生成器输出。
所有响应均使用 `Cache-Control: private, no-store`、`Referrer-Policy: no-referrer` 和 `nosniff`；代理也不得缓存订阅/管理响应。
旧生成 API 保持无 Cookie 的兼容调用方式；它们只生成/暂存结果，不能管理持久订阅，同样受请求大小、输出大小及速率限制。

#### 本地验证

```bash
gem install --user-install minitest --version '~> 5.25' --no-document
gem install --user-install sqlite3 --version 2.8.1 --no-document
ruby -Itest test/generate_mihomo_config_test.rb
ruby -Itest test/subscription_store_test.rb
ruby -Itest test/subscription_store_migration_test.rb
ruby -Itest test/subscription_encryption_test.rb
ruby -Itest test/web_subscriptions_test.rb
node --test test/web_form_test.cjs
```

#### 本地构建（无需等待 GHCR 发布）

```bash
docker build -t mihomo-config-web:local .
MIHOMO_WEB_IMAGE=mihomo-config-web:local docker compose up -d --wait
```

`.dockerignore` 使用白名单，Dockerfile 也只显式复制运行代码、本地编辑器资源和公开示例；
不会将私人 values、生成的配置、订阅凭据或 `.git` 打进镜像。运行环境无需 Node.js 或额外应用 gem。

#### GitHub Actions 构建与发布

[`.github/workflows/docker.yml`](.github/workflows/docker.yml) 自动执行：

- PR 到 `main`：运行生成器、表单、订阅持久化与 HTTP 生命周期/安全测试，构建原生镜像，并通过 Compose 测试页面、健康检查、IP4P、WG 生成和下载；不发布镜像。
- 推送 `main`：测试通过后发布 `latest` 和 `sha-<短提交号>`。
- 推送 `v*` 标签：发布同名镜像标签（如 `v1.0.0`）及提交号标签。
- 支持 Actions 页面手动运行；只有 `main` 分支运行会更新 `latest`。
- 发布 `linux/amd64` 和 `linux/arm64`，使用仓库自带的 `GITHUB_TOKEN` 登录 GHCR，无需 Docker Hub 凭据。

Actions 固定到具体提交 SHA；需允许仓库 Actions 运行及 workflow 的 `packages: write` 权限。
这套自动化不执行真实订阅下载或 WG 连通性验证，也不等于对 Web 服务做了完整的安全审计。

### REST API

Web 服务启动后还提供版本化 REST API：

```bash
# 健康检查
curl http://127.0.0.1:4567/api/v1/health

# 创建配置，values 可以是 JSON 对象或完整 YAML 字符串
curl -X POST http://127.0.0.1:4567/api/v1/configs \
  -H 'Content-Type: application/json' \
  -d '{"values":{"proxy_providers":[],"local_proxies":[],"local_rules":[]}}'
```

创建接口返回 `id` 和 `download_url`。随后可以查询生成结果，或直接下载：

```bash
curl http://127.0.0.1:4567/api/v1/configs/<id>
curl -OJ http://127.0.0.1:4567/api/v1/configs/<id>/download
```

`POST /api/generate` 为当前页面返回 `{config, source, message}`；`source` 是本次生成实际使用的输入（YAML 字符串原样保留，对象转成 YAML）。它不会持久保存输入。旧版 `/api/v1/configs` 的临时结果和下载不包含 `source`。

匿名订阅 API（管理凭据仅在 `mihomo_session` Cookie 中；所有非 GET 请求均为 JSON，要求上述 Origin/Host/自定义头）：

| 方法与路径 | 请求 / 返回 |
| --- | --- |
| `POST /api/identity` | `{}`；已有有效身份不轮换，无身份时创建；首次返回 `recovery_code` 并设置 Cookie |
| `GET /api/subscriptions` | 返回 `subscriptions: [{id, name, has_source, url, updated_at}]`，不创建身份、不返回源文件 |
| `GET /api/subscriptions/<id>/source` | 仅所属身份可读，返回 `{id, name, source}`；旧记录的 `source` 为 `null` |
| `POST /api/subscriptions` | `{name, source: "values YAML", config: "完整成品 YAML"}`；返回 `{id, name, has_source, url, updated_at}` |
| `PUT /api/subscriptions/<id>` | `{name, source, config}`；原子替换源文件与成品，URL 不变 |
| `PATCH /api/subscriptions/<id>` | `{name}`；只重命名，源文件、成品与 URL 不变 |
| `POST /api/subscriptions/<id>/reset` | `{}`；更换只读 URL，返回新元数据 |
| `DELETE /api/subscriptions/<id>` | `{}`；删除，返回 `{deleted: true}` |
| `POST /api/identity/recovery` | `{}`；显式重置旧恢复码，返回新的 `recovery_code`，所有已登录设备保持有效 |
| `POST /api/identity/recover` | `{recovery_code: "..."}`；可重复使用，新设备设置独立 Cookie，已有同身份有效 Cookie 则复用且不再设置 Cookie；始终返回 `recovery_code: null`，原恢复码保持有效 |
| `GET /s/<token>` | 无需 Cookie；只读原始完整 YAML 字节，失效令牌返回 404 |

身份 ID、管理会话、恢复码、订阅 ID 与只读令牌分别使用独立的 32 字节加密随机数。ID 不是凭据。
非所属订阅与不存在订阅统一返回 404；无效会话 401、来源校验失败 403、容量满 409、过大请求 413、无效配置 422、限速 429。
兼容旧客户端：创建/更新仍接受仅 `{config}`，未提供名称时创建为“未命名配置”、更新保留原名；未提供源文件的更新会清除旧源文件，避免与新成品错配。源文件必须是 YAML 根映射；失败更新不会替换原源文件或成品。
管理 API 接收已渲染快照，不重新调用生成器；校验 YAML 根映射含 `proxy-groups` / `rules` 数组，不保证任意手工上传配置的 Mihomo 运行有效性。正常锚点、别名值和合并可用；拒绝复杂/别名映射键、循环/前向别名、超过 64 层的语法树或展开后超过 100000 个节点的别名图，防止小文件消耗过量校验资源。

缺少 `port`、`web_port`、`tun_device`、`dns_mode`、`dns_split_cn_foreign`、`group_mode` 或 `web_secret` 时会自动补默认值。

## 主要配置

```yaml
# simple 或 detailed，默认 simple
group_mode: simple

# 默认使用 Yacd-meta；两项均可覆盖
external_ui: ./Yacd-meta-gh-pages/
external_ui_url: https://github.com/MetaCubeX/yacd/archive/gh-pages.zip

proxy_providers:
  - name: main
    # 节点名称会变为 Main | 原节点名；省略时使用 name
    prefix: Main
    url: https://example.com/subscription.yaml

local_proxies: []
local_proxy_groups: []
local_rules: []
```

`external_ui` 是 Mihomo 面板目录，`external_ui_url` 是 Mihomo 自动下载面板的压缩包地址。默认面板为 `Yacd-meta-gh-pages`，用户可以替换为其他兼容 Mihomo API 的面板。

订阅的 `prefix` 会转换为 Mihomo 的 `override.additional-prefix`。订阅下载默认使用 `DIRECT`；需要通过代理更新时，可以在对应 provider 中显式设置 `proxy`。

### 同名节点订阅合并

生成页面可以多次填写同一个订阅名，例如：

```text
main | https://example.com/one.yaml | Main
main | https://example.com/two.yaml | Main
```

两条链接的节点都会进入 `all_nodes` 和对应地区组，后面的来源不会覆盖前面的来源。YAML / API 的 `proxy_providers` 列表同样支持多个相同 `name`（按名称精确匹配，区分大小写）。

- 完整条目完全相同时去重；同一个 URL 的前缀、筛选、请求头等参数不同则分别保留，不丢弃设置。
- Mihomo 的一个 HTTP provider 只能使用一个 URL，所以内部生成 `main`、`main__2` 等独立 provider，并自动避开用户已经使用的名称。这是来源汇总，不是把 URL 填成数组，也不是由生成器下载节点。
- 各来源使用独立 HTTP 缓存；重复的显式 `path` 自动加后缀，避开其他已指定路径。前缀省略时仍使用原订阅名，不带内部编号。
- 自定义策略组中的 `use: [main]` 会展开为全部同名来源，`config_overrides.proxy-groups` 中的 `use` 也适用；需要选择单个来源时请为它填写不同的订阅名。
- **不按节点名称去重**，不合并“我的配置订阅”中发布的完整配置链接。已发布的旧配置须重新生成后主动更新，才会应用新行为。

### YAML / API 指定订阅节点的分组

```yaml
# main、backup 对应上面的 proxy_providers.name；不填写 URL 或节点前缀。
group_providers:
  my_proxy: [main]
  combined: [main, backup]
```

上述配置把 `main` 的所有节点加入 `my_proxy`，并建立 `combined` 组汇总两份订阅。底层使用 Mihomo 原生 `use`，仍由客户端下载和更新订阅，不需要服务器聚合。所选订阅仍保留在原有 `all_nodes` / 地区组中。

- 已有目标组保留手写节点、类型和其他选项；地区组原有筛选仍生效。如需展示全部节点，请选择 `my_proxy` 或新建无筛选的组。
- `my_proxy` 没有手写节点时优先使用所选订阅节点；没有加载到任何节点时仍按原有策略回退 `DIRECT`，并非节点连接失败就切换直连。
- 新组默认选择 `<组名>_auto`，使用 `url_test` 设置，只对该组所选订阅的节点测速；也可以手动选单个节点。例如 `vps_cc: [vps_cc]`、`vps_bv: [vps_bv]` 各自拥有独立 auto，不需要在列表中填写 `auto`。同名组与订阅可以照常填写，生成器会区分内部名称，保留节点前缀和缓存路径。
- 新组为 `select`，自动作为选项加入 `proxy`、`default`、`final` 以及当前模式已生成的基础业务组和服务组（如 `ai`、`media`、`apple`，detailed 模式还包括 `openai`、`youtube` 等），只追加选项，不改变原默认选择；没有加载到任何节点时使用 `REJECT`。此设置不会自行添加分流规则。
- 新组不会自动嵌套进地区组及其自动测速组、`all_nodes`、`my_proxy`、`ad_block`、内网 WireGuard 专用组、故障回退内部组或其他自定义组。给已有目标组追加订阅时，也不会改变该组被其他组引用的范围。
- 填写订阅原名会包含全部同名来源；未知订阅名、空列表、与节点同名或保留名称冲突的目标组会报错，不会静默忽略。
- `config_overrides` 仍最后应用；如果整体覆盖 `proxy-groups`，需要自行保留这些分组。

### 机场优先、自建节点保底（自动故障转移）

测速成功只表示该节点能访问探测地址，不保证所有网站、DNS、UDP 或已有长连接都正常。可选 `failover` 使用 Mihomo 原生 `fallback`，按顺序优先机场，机场探测失败后切到自建线路，恢复后自动返回；不是按最低延迟反复换节点。

**网页操作**：先填入机场和自建节点的 Clash 订阅，再展开「节点订阅 → 机场优先 · 自建节点保底」，勾选启用，分别选择优先/保底订阅。生成后，在客户端把 **`proxy` 选择为 `failover`**；只新增可选组，不擅自改变旧的选择或已发布订阅。默认跟随 `proxy` 的服务组会使用它，手动指定其他地区/节点的流量不会自动跟随。

自建的是裸节点而非订阅时，在 YAML 中通过 `local_proxies` 定义节点，并按名称选择：

```yaml
# 接在已有 proxy_providers / local_proxies 后；main、backup 是机场订阅名，local_ss 是自建节点名。
failover:
  primary: [main, backup]
  backup_nodes: [local_ss]
  # backup: [self_hosted]  # 也可使用独立的自建节点订阅（需已定义）
  url: https://www.google.com/generate_204
  expected_status: 204
  interval: 30       # 秒；节点很多可调为 60–120
  timeout: 5000     # 毫秒
```

- 不配置或填写 `failover: {}` 时，输出保持原样。启用后生成可见 `failover` 和隐藏的 `failover_primary` / `failover_backup`，这些名称不能与已有组、节点、订阅或 `group_providers` 目标冲突。
- 同名订阅展开为全部来源；机场与保底订阅不能重叠。各池按节点顺序选可用项；保底池同时填裸节点和订阅时，裸节点排在前面。不要在面板中手动锁定 fallback 的成员，否则自动优先顺序可能被客户端覆盖。
- 池内排除直连/拒绝等占位节点，空池为 `REJECT`；两侧都不可用时连接失败，不擅自回退 `DIRECT`。只探测/切换指定节点，不引用可能含直连的 `my_proxy`，内网 WG 不会自动加入。
- **同步覆盖所选订阅的健康检查**：开启持续检测、使用同一 URL / 期望状态码 / 间隔 / 超时。仅修改组的 `interval` 不足以改变 Mihomo 已配置的 provider 检查周期；未选择的订阅不受影响。`max-failed-times: 2` 用于连接失败触发复检，并非“连续两次测速失败才切换”。
- 默认检查 HTTPS 返回 204；自定义 URL 时配套填写真实的期望状态码。建议使用可信、稳定且能代表常用网络的 HTTPS 端点。单个探测地址仍有局限，不能保证所有网站可用。
- 切换并非无缝：需要探测与超时时间，节点多时还受检测队列影响；已有连接可能需要应用重连。订阅更新失败但缓存节点仍能连接时，继续使用缓存是正常行为。
- 自建线路应能独立连接，最好与机场分属不同服务商/网络；裸节点不能依赖其他 `dialer-proxy`（可为 `DIRECT`），自建订阅中的节点也不要通过机场套娃。全局出口不可用、本地 DNS/运营商故障不一定能靠切节点解决。
- `config_overrides` 仍最后应用，能显式替换健康检查或分组；高级覆盖后的行为由使用者负责。

排查偶发“有延迟但没网”时，可先固定到一个自建节点对照，检查客户端日志区分 DNS 解析失败、节点连接超时与 TLS 握手错误，再比较 IPv4/IPv6、UDP/QUIC 或 MTU；不要同时盲改多项参数。分享日志时请脱敏订阅 URL、服务器地址、密码和密钥。

本地行为回归（Python 3 + Ruby + Mihomo，使用临时目录和回环假节点，不读取真实订阅）：

```bash
MIHOMO_BIN=/path/to/mihomo python3 script/check_failover_runtime.py
```

它验证优先级、错误 HTTP 状态不能判为健康、机场故障切换/恢复回切、空订阅与全部失败不走直连，并实际发送代理请求确认出口。

## 最终配置覆盖

在 values 中使用 `config_overrides`，可覆盖模板输出中的任意 Mihomo 字段，或增加核心支持的实验/插件配置：

```yaml
config_overrides:
  ipv6: true
  dns:
    ipv6: true
  experimental:
    dialer-ip4p-convert: true
```

只设置 `dns.ipv6` 不会丢失原来的 `nameserver`、`fake-ip-filter` 等其他 DNS 项。
此入口在模板渲染、`fake_ip_filter` 追加完成后执行，优先级最高；最后仅将策略组 `use` 中的同名订阅引用展开为实际 provider 列表。
生成文件把 `config_overrides` 中的配置块按你填写的顺序放在最前面，块内也优先显示你填写的字段，
其余默认字段随后保留。同一个配置键只输出一次；显示顺序本身不会改变 Mihomo 的匹配优先级。

- 配置块（mapping）递归合并；未提及的字段保留。
- 列表整体替换，不按名称合并或自动追加。例如覆盖 `rules`、`proxies`、`proxy-groups` 时需给出完整列表。
- 标量直接替换，`false`、`0`、空字符串等不会被当成未配置。
- `null` 写成 YAML 空值，不表示删除字段；`{}` 是空合并，不会清空已有配置块。
- 使用最终 Mihomo 字段名，例如 `mixed-port`、`external-controller`，不是生成器输入名 `port`、`web_port`。
- 未设置或写成 `{}` 时通常保持输出格式；设置 `group_providers`、非空覆盖或自定义策略组需要展开同名订阅引用时，会重新序列化 YAML，不保留模板注释和原有排版。
- 自定义字段仅透传，不安装插件、不保证当前核心识别；覆盖造成的无效策略引用等需自行校验。

节点级字段（例如 WireGuard 的 `ip-version`、密钥、`allowed-ips`）继续写在 `local_proxies` 节点内，原样传递。
除顶层已提供的快捷开关（如 `ipv6`、`dns_mode`、`ai_ipv4_only`）外，只在 values 顶层填写 `dns`、`tun`、`experimental` 等原生 Mihomo 配置块不会自动覆盖模板，必须放到 `config_overrides` 内。
Web 的“编辑配置文件”模式、REST API 的 `values` 对象或 YAML 字符串也支持这个入口；表单模式暂未单独提供编辑控件。

## 精简 Fake-IP 例外

`dns.fake-ip-filter` 是 DNS 兼容性例外：命中的域名返回真实 IP，而不是 Fake-IP。
它不是直连列表，最终走代理还是直连仍由 `rules` 决定。
在 `fake-ip` 模式下建议保留常用例外，但不需要把所有音乐、游戏、视频服务都放进默认列表。

```yaml
# 默认 basic：18 条常用例外 + private 集合（19 条）。
# compat：89 条历史例外 + private 集合（90 条）；AI 开关可额外追加一条 AI 集合。
fake_ip_filter_mode: basic

# 按需追加，自动去除重复项；两种模式都支持。
fake_ip_filter:
  - music.163.com
  - +.my-device.test
```

这是默认 DNS 行为的调整，不只是折叠显示：精简后，未列出的服务会正常使用 Fake-IP。
若特定音乐/游戏/设备出现兼容问题，可追加其域名，或设置 `fake_ip_filter_mode: compat`。
精简列表不保证覆盖所有设备、校时服务或游戏的需求；切换前后应结合自己的应用验证。

如要完全自定义列表，仍可使用最高优先级的覆盖入口：

```yaml
config_overrides:
  dns:
    fake-ip-filter:
      - '*.lan'
      - '*.local'
      - +.my-device.test
```

该列表会替换所选模式的默认列表及 `fake_ip_filter` 追加项。
写成 `fake-ip-filter: []` 可清空生成配置中的此列表，但不推荐在未验证兼容性的情况下直接清空。

## WireGuard 内网快速配置

在 values 中添加 `wireguard` 列表，即可自动生成节点、独立分组和内网分流规则。
完整示例见 [`config-values-wireguard.example.yaml`](config-values-wireguard.example.yaml)。
每个条目对应单个 peer；多 peer 高级配置仍放在 `local_proxies` 中手动配置。

```yaml
wireguard:
  - name: office
    server: wg.example.com
    port: 51820
    ip: 10.7.0.2
    private-key: REPLACE_WITH_CLIENT_PRIVATE_KEY
    public-key: REPLACE_WITH_SERVER_PUBLIC_KEY
    allowed-ips:
      - 10.7.0.0/24
      - 192.168.50.0/24
```

先替换示例中的服务器、隧道地址和密钥；占位密钥会被校验拒绝，不能直接连接。
`ip` / `ipv6` 是客户端在隧道内的地址，不带 `/24` 等掩码。密钥必须为 Base64 编码的 32 字节值。
`name` 使用小写英文开头，可包含数字、下划线和连字符。

上例自动生成：

- 节点 `wg_office_node`（默认 `udp: true`）；
- 独立 `select` 组 `wg_office`，选项为 `wg_office_node` 和 `REJECT`；
- `IP-CIDR,10.7.0.0/24,wg_office,no-resolve`；
- `IP-CIDR,192.168.50.0/24,wg_office,no-resolve`。

**默认规则位置**为手写规则之后、默认 SSH/22 端口直连及私有域名/IP 直连之前，
因此访问上述内网（包括 SSH）不会先被默认 `DIRECT` 规则匹配。
`local_rules` / `proxy_rules` / `direct_rules` / `group_rules` 仍然优先，宽泛的手写规则可能覆盖 WG 自动规则。
WG 节点和分组不会自动加入 `my_proxy`、`proxy`、地区组或其他普通出口组；隧道失败不自动回落直连。
可在面板将 `wg_office` 切到 `REJECT` 来拒绝访问这些目标。

### 收窄网段、追加域名及多个隧道

```yaml
wireguard:
  - name: office
    # ...同上填写 server / port / ip / 密钥...
    allowed-ips: [10.7.0.0/24, 192.168.50.0/24]
    routes: [192.168.50.0/24]
    domains: [office.internal]
```

- 不写 `routes` 时，按 `allowed-ips` 自动生成 IP 规则；显式填写时，只为 `routes` 生成 IP 规则。
- `routes` 必须包含在 `allowed-ips` 中；支持 IPv4/IPv6 CIDR，IPv6 自动生成 `IP-CIDR6`。
- `domains` 为裸域名，自动生成 `DOMAIN-SUFFIX`，匹配自身及子域名；不接受 URL、通配符或完整规则文本。
- `routes: []` 配合非空 `domains` 可仅按域名分流。内网域名需要可用的 DNS；此功能不自动配置内网 DNS。
- 若 `allowed-ips` 包含 `0.0.0.0/0` 或 `::/0`，必须显式提供较窄的 `routes`，或用 `routes: []` 配合域名。
  内网快速模式拒绝生成 `/0` 分流，以免意外接管全局流量。
- 可以添加多个命名不同的条目，例如 `office`、`home`。规则按填写顺序生成，重叠网段/域名先匹配前面的条目，建议避免重叠。
- `pre-shared-key`、`mtu`、`persistent-keepalive`、`ip-version`、`remote-dns-resolve`、`dns` 等节点参数原样透传。
  IPv6 开关和 IP4P 等实验功能仍通过 `config_overrides` 配置，不自动启用；是否可用取决于核心及网络环境。
- `config_overrides` 仍具有最终优先级；整体替换 `proxies`、`proxy-groups` 或 `rules` 会替换自动生成的对应列表。

```bash
# 先复制示例并填写自己的配置，不要将真实密钥提交到仓库。
cp config-values-wireguard.example.yaml config-values-wg.yaml
ruby generate_mihomo_config.rb --values config-values-wg.yaml --output config-wg.yaml
```

CLI、Web 的 WG 表单 / 完整 YAML 编辑模式和 REST API 的 `values` 输入都使用此入口。
生成器只生成配置，不负责建立隧道、修改系统路由或验证服务端转发能力。
字段参考：[Mihomo WireGuard 文档](https://wiki.metacubex.one/config/proxies/wg/)。

## 代理组模式

### simple

使用简单分类组，并保留独立的 `apple`、`apple_download` 和 `bahamut` 分组：

```text
proxy → all_nodes → all_nodes_auto → 订阅节点（有订阅时默认）
ai → proxy
game → proxy
media → proxy
chat → proxy
dev → proxy
cloud → proxy
apple → cloud → proxy
apple_download → china → DIRECT
bahamut → tw → tw_auto → 台湾订阅节点
download → proxy
adult → proxy
china → DIRECT
other → proxy
final → proxy（默认，可独立选择其他策略组）
```

### detailed

详细服务组默认引用对应的简单分类组：

```text
openai → ai → proxy → region → node
claude → ai → proxy → ...
steam → game → proxy → ...
netflix → media → proxy → ...
bilibili（国内）→ china → DIRECT
biliintl → media → proxy → ...
bahamut → tw → tw_auto → 台湾订阅节点
github → dev → proxy → ...
```

详细组只是增加控制粒度，不重复维护节点列表。用户可以在详细组中直接选择地区或 `DIRECT` 覆盖父级默认选择。面板中按“核心出口 → AI 专区 → 业务分区（父组紧跟高频子组）→ 直连/拦截/兜底 → 节点池与地区组”的顺序排布，低频和历史兼容组默认加 `hidden: true`。

精简后的详细高频子组包括（其余冷门同类自动归入父组，所有分流规则保留）：

- AI：`openai`、`claude`、`gemini`、`google`（`ai` 及这些 AI 子组均包含 `my_proxy` 选项；Copilot 等其余 AI 归入 `ai`）
- Media：`youtube`、`netflix`、`tiktok`、`bahamut`（`bahamut` 在 simple 模式中也保留；Disney+ / Prime / HBO / Twitch / Spotify 归入 `media`）
- Chat：`telegram`（Discord / WhatsApp / X 等归入 `chat`）
- Dev：`github`（GitLab / Docker / `category-dev` 归入 `dev`）
- Game：`steam`（Epic / Blizzard / PS / Xbox / Nintendo 归入 `game`）
- Cloud：`apple`（simple 模式中也保留；Microsoft / OneDrive 归入 `cloud`）

默认自动隐藏（`hidden: true`）：全部 `*_auto` 测速子组，以及 `apple_download`、`webrtc`、`default`、`domestic`、`other`。
此外可通过顶层 `hidden_groups`（数组）按需隐藏面板里的任意分组（如 `[download, adult, bahamut, kr, eu]`），不影响规则分流和代理引用。

### 默认代理出口与升级检查

有订阅时，`all_nodes` 的首选及 `default-selected` 均为隐藏测速组 `all_nodes_auto`，只测速订阅节点，并排除 direct/reject/pass 等占位节点。空订阅池使用 `REJECT`，不会自动改走 `my_proxy` / `DIRECT`。`all_nodes` 仍可手动选具体订阅节点或 `my_proxy`。该自动组可以跨地区切换；对地区有要求的服务应选对应地区组。

没有订阅时保留原来的 `all_nodes → my_proxy` 行为：有手写节点就使用手写节点，两者都没有则直连。自动组此时只有 `REJECT`，不作为默认出口。

更新代码不会自动修改已生成文件或已发布订阅。请重新生成并重载；Web 已发布配置需要“编辑源配置 → 生成 → 更新原订阅”，客户端再刷新订阅。`profile.store-selected` 会恢复旧选择，请确认 `proxy = all_nodes`、`all_nodes = all_nodes_auto`；主动使用 `failover` 或手选地区的用户可保持自己的选择。不要为切换默认值清空个人配置。

### final 独立兜底选择

未匹配规则的流量仍由 `MATCH,final` 处理。`final` 默认选择 `DIRECT`（减少未收录或内网流量误走代理），但可以独立改选 `proxy`、地区组、`all_nodes`、`my_proxy`、简单分类组或 `apple`；detailed 模式还可选择 `openai`、`netflix` 等已生成的详细服务组，不再仅有 `proxy` / `DIRECT` 两个选项。

`final` 可选择地区组、`ad_block`、WG 组及新建的订阅分组等出口，不再单列地区、`all_nodes` 和订阅分组的自动测速子组。需要自动选择时，请进入对应父组选择其 `*_auto`。这些子组在配置中保留 `hidden: true`，面板是否隐藏独立卡片取决于客户端。`final` 排除自身以及直接或间接引用它的自定义组，以免形成循环。选择 WG 组不会扩大其 `allowed-ips`，选择 `ad_block` 可能拒绝流量；这些选项不会默认启用。其他组原有的默认出口不变，`china` 仍优先直连且仅保留一个 `DIRECT`。

### Apple 独立分组

`apple` 在 simple / detailed 两种模式中均为可见的 `select` 组，Apple 和 Apple 中国区规则集（`apple_domain`、`apple_cn_domain`）均指向它，默认跟随 `cloud`。系统下载/更新子集 `apple-update` 会更早匹配到独立的 `apple_download`，默认跟随 `china`（通常为 DIRECT），也可自行改为代理。不将整个 `apple-cn` 或所有 App Store/Apple Music 流量强制直连。

### 国内下载与地区媒体

- `steam_cn_domain` 使用上游 `steam@cn`，先于 `steam_domain` 匹配，进入 `china`。其他 Steam 流量仍交给 `game`（simple）或 `steam`（detailed）；不强制把全球 `steamcontent.com` 直连。
- `bahamut` 在两种模式中都独立可选，默认 `tw → tw_auto`。没有台湾节点时遵循地区组的拒绝连接策略，不自动借用其他地区或直连。测速成功不保证解锁，必要时在面板手选可用台湾节点。
- Bilibili 国内仍走 `china`，Bilibili 国际仍走 `media`。
- 上述例外位于内置广告规则之后，原有手写规则、WG 内网规则和自定义规则集仍有更高优先级。

## 地区组

所有地区组使用 `select`，默认选择对应的隐藏 `url-test` 自动组，也可手动选择匹配地区的订阅节点：

```text
hk
jp
tw
sg
us
kr
eu
others
```

地区组显示为 `jp`、`hk` 等名称，每组的首项和默认选择是 `jp_auto`、`hk_auto` 等自动组。自动组设置 `hidden: true`，不单独占用面板的组列表，但仍可在对应地区组中选中。选择具体节点后会固定使用该节点，要恢复自动切换请重新选中对应的 `*_auto`。

地区组和自动组均不包含 `my_proxy`、`DIRECT` 或手写节点；自动组只引用订阅节点，不引用地区父组或其他策略组，避免循环引用和绕到直连。手写节点仍通过独立的 `my_proxy` 使用。

自动组默认每 300 秒重新测速，`lazy: false` 保持持续健康检查；测速发现当前节点不可用时会选择其他可用节点，正常情况下新节点需快超过 `tolerance`（默认 50ms）才切换。切换依赖健康检查结果，不保证业务请求无缝恢复，也不会跨地区切换。`url_test` 可覆盖这些参数，其中 `url`、`interval`、`lazy` 同时用于订阅默认的 `health-check`；订阅自己显式配置的 `health-check` 仍优先。

无订阅时自动组只包含 `REJECT`；订阅中没有匹配节点时通过 `empty-fallback: REJECT` 拒绝连接，避免空组隐式直连。需要支持 `empty-fallback` 的 Mihomo 核心，建议升级到最新稳定版。

升级后请重新生成并重载配置。面板可能恢复之前缓存的选择，而不是采用新的默认项；如需自动切换，请确认地区组选择的是对应的 `*_auto`。

`eu` 覆盖英国、德国、法国、荷兰、意大利、西班牙、瑞典、瑞士、奥地利、波兰、俄罗斯等常见欧洲节点，并排除已单独处理的亚洲、美国和中国节点。

## 规则来源

默认提供 **71 个独立更新的规则提供者**，不是把少量手写域名当作全部覆盖。
服务规则主要来自 [MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)，广告另保留旧版的
[217heidai/adblockfilters](https://github.com/217heidai/adblockfilters)。

| 类别 | 内置 provider | 说明 |
| --- | --- | --- |
| 基础域名 | `ads`、`private`、`cn`、`non_cn`、`tracker` | 保留原有入口 |
| AI / Google | `openai_domain`、`claude_domain`、`gemini_domain`、`copilot_domain`、`xai_domain`、`perplexity_domain`、`groq_domain`、`cursor_domain`、`windsurf_domain`、`poe_domain`、`huggingface_domain`、`meta_ai_domain`、`jetbrains_ai_domain`、`elevenlabs_domain`、`ai_domain`、`googlefcm_domain`、`google_domain`、`google_cn_domain` | 专用 AI 集 + 综合 AI 集 + 模板补充（含 OpenAI LiveKit 语音前置、Arkose 人机验证、Azure OpenAI / AWS Bedrock / NVIDIA NIM 等云端 AI API 及海外 Agent/多模态域名）；Google 域名/IP 归入 `ai`（detailed 模式下归入 `google` → `ai`），且规则层与 `ai_ipv4_only` DNS 层均位于 `youtube_domain` 之后以免影响 YouTube |
| 游戏 | `steam_cn_domain`、`steam_domain`、`epic_domain`、`blizzard_domain`、`ps_domain`、`xbox_domain`、`nintendo_domain`、`games_domain` | 平台集 + 游戏综合集 |
| 媒体 | `youtube_domain`、`netflix_domain`、`disney_domain`、`prime_domain`、`hbo_domain`、`twitch_domain`、`spotify_domain`、`tiktok_domain`、`bilibili_domain`、`biliintl_domain`、`bahamut_domain` | 保留国内/海外媒体的匹配覆盖 |
| 通信 | `telegram_domain`、`discord_domain`、`whatsapp_domain`、`twitter_domain`、`facebook_domain`、`instagram_domain`、`reddit_domain` | 按 simple/detailed 路由到父组或服务组 |
| 开发/云服务 | `github_domain`、`gitlab_domain`、`docker_domain`、`dev_domain`、`apple_update_domain`、`apple_domain`、`apple_cn_domain`、`microsoft_cn_domain`、`bing_cn_domain`、`microsoft_domain`、`onedrive_domain` | `microsoft_cn_domain` / `bing_cn_domain` 先于 Microsoft 直连；OneDrive 先于 Microsoft；`dev_domain` 兜底开发者生态（位于 Google/Apple/Microsoft 之后） |
| 成人内容 | `ehentai_domain`、`porn_domain` | 路由到 `adult` |
| IP | `private_ip`、`google_ip`、`netflix_ip`、`telegram_ip`、`twitter_ip`、`facebook_ip`、`cn_ip` | `behavior: ipcidr`，其中 `google_ip` 归入 `ai` / `google` |
| 广告聚合 | `adblock_mihomo`、`awavenue_ads` | 217heidai 与秋风广告规则 MRS 版，与 `ads` 一起进入 `ad_block` |

MetaCubeX 的域名集使用 `meta/geo/geosite/*.mrs`，IP 集使用 `meta/geo/geoip/*.mrs`，每 24 小时刷新；
`adblock_mihomo` 使用 `main/rules/adblockmihomo.mrs`，每 8 小时刷新；两者均通过 `testingcf.jsdelivr.net` 镜像直连拉取（与 `geox-url` 一致）。
目录及保留名称由生成器的同一份规则目录定义，避免与 `custom_rule_providers` 重名后静默覆盖。

从 GEOSITE 改为独立 MRS 的部分仍来自同一上游，不能只凭 provider 数量声称覆盖增加。
实际补充包括：恢复 217heidai 广告源、恢复 Google/Netflix/Twitter 的 IP 分流、补充私有 IP，
以及 Claude/Gemini/Copilot 的完整上游集合与 AI 综合集合；同时在模板内保留了 OpenAI CDN/存储域名、Claude/Copilot 核心域名及 Gemini 补充域名（含上游暂未收录的 `waa-pa.clients6.google.com`、`ogads-pa.clients6.google.com`、`ogs.google.com`、`optimizationguide-pa.googleapis.com`、`developerprofiles-pa.googleapis.com`、`aiplatform.googleapis.com`、`colab` 等），并在 `sniffer` 中启用 `QUIC` 与 `parse-pure-ip` 嗅探，避免 HTTP/3 流量落入 `google_ip`。
IP 规则使用 `no-resolve`，可匹配已有目标 IP，但不会为了匹配主动解析一个仅有域名的请求。

规则顺序为：

```text
local_rules → proxy_rules → direct_rules → group_rules
→ wireguard 自动内网规则
→ SSH / 端口规则
→ custom_rule_providers
→ private / private_ip
→ adblock_mihomo / ads / tracker
→ AI、Game、Media、Chat、Dev、Cloud 的域名规则
→ Google / Netflix / Telegram / Twitter 的 IP 规则
→ cn / cn_ip
→ non_cn
→ MATCH,final
```

所有内置 HTTP 规则集默认通过 `DIRECT` 下载，消除对尚未可用的代理组的依赖；这不保证网络或上游始终可达。
`proxy` / `all_nodes` 在没有订阅或手写节点时仍可通过 `my_proxy` 回退到 `DIRECT`；地区组不使用这条回退路径，空组拒绝连接。
更新失败时可使用已有的本地 `path` 缓存；首次启动无网络且无缓存时，不能保证远程规则可用。
广告误拦截时，可用优先级更高的自定义直连规则放行，或将 `ad_block` 切到 `DIRECT`。

### 如何验证规则源

```bash
# 离线结构回归；安装 mihomo 时也校验生成的 simple/detailed 配置
ruby -Itest test/generate_mihomo_config_test.rb

# 在线检查：需要 ax、mihomo；会下载所有内置源，不读取你的 values 或私人订阅
ruby script/check_rule_providers.rb
```

在线脚本逐一下载 MRS、调用 Mihomo 解码、检查非空内容及代表性域名/IP 样本，打印每个源的记录数与 SHA-256；
任何失败都会返回非零退出码。临时文件在检查后清理，不改用户配置或运行中的 Mihomo。
它证明的是“此时来源可用、内容可解析、样本包含”，不是全互联网覆盖率。
`mihomo -t` 仅用于配置校验，不能代替这些下载检查，也不能代替实际流量的命中日志验证。

旧配置中的 Emby 专用列表、个人源 IP 直连、UDP/443 拦截及个别站点偏好仍应通过下面的自定义入口配置，
不会自动复制成所有用户的默认规则。

用户自定义规则集同样支持 `url`、`path`、`format`、`behavior`、`interval`、`proxy` 和 `rule_options`：

```yaml
custom_rule_providers:
  - name: private_ai
    behavior: classical
    format: text
    url: https://example.com/private-ai.list
    policy: ai
    # 默认 DIRECT，也可以写 proxy: proxy
```

除了优化后的默认规则外，可以用简单列表把自定义规则直接插入指定策略组。列表项通常只写匹配器，生成器会自动追加策略：

```yaml
proxy_rules:
  - DOMAIN-SUFFIX,example-proxy.test

direct_rules:
  - DOMAIN-SUFFIX,example-direct.test

group_rules:
  chat:
    - DOMAIN-SUFFIX,example-telegram.test
  media:
    - DOMAIN-SUFFIX,example-media.test
```

`proxy_rules` 和 `direct_rules` 分别路由到 `proxy` 和 `DIRECT`。`group_rules` 中已有的内置、自定义、WG 分组直接复用，保留原有类型、默认项和节点；不存在的名称自动创建 `select` 组，候选项为 `proxy / hk / jp / tw / sg / us / kr / eu / others / DIRECT`，默认 `proxy`，并出现在 `final` 中。不把新组反向塞进它依赖的 `proxy` 或地区组，避免循环。

例如 `media` 已存在就不会重复创建；`sports` 不存在就新建。simple 模式显式写 `telegram` 时会创建默认跟随 `proxy` 的自定义组，但**不会**启用 detailed 的 Telegram 内置规则；原 Telegram 流量仍默认进入 `chat`。节点同名或保留名冲突会报错，`DIRECT` / `REJECT` 等内置动作不会被创建成组。

### 在快捷规则中直接添加 providers

三个快捷入口同时兼容原来的字符串列表和下面的对象写法，`rules` / `providers` 均可省略：

```yaml
proxy_rules:
  rules:
    - DOMAIN-SUFFIX,example-proxy.test
  providers:
    - name: extra_proxy
      url: https://example.com/proxy.mrs
      behavior: domain
      format: mrs

direct_rules:
  providers:
    - name: extra_direct
      url: https://example.com/direct.yaml
      behavior: classical
      format: yaml

group_rules:
  sports:
    rules:
      - DOMAIN-SUFFIX,example-sports.test
    providers:
      - name: sports_ip
        url: https://example.com/sports-ip.mrs
        behavior: ipcidr
        format: mrs
        rule_options: [no-resolve]
  media:
    - DOMAIN-SUFFIX,example-media.test  # 旧写法可混用，复用已有 media
```

自动生成 `RULE-SET,extra_proxy,proxy`、`RULE-SET,extra_direct,DIRECT`、`RULE-SET,sports_ip,sports,no-resolve`，同时建立对应的 `rule-providers`。不必填写 `policy`；若填写，必须与所在块的目标一致。

- 这里是**分流规则集**，不是 `proxy_providers` 的节点订阅。
- 每个 provider 必填 `name`、`behavior`、`format`，HTTP 规则集需 `url`，本地文件需 `path`（使用配置的客户端必须能访问该文件）。支持 `interval`、`proxy`、`rule_options` 等既有设置。
- 名称使用英文字母/数字/下划线/连字符，必须在所有快捷入口和 `custom_rule_providers` 之间唯一，不能覆盖内置规则集。`mrs` 只支持 `domain / ipcidr`，不支持 `classical`。
- HTTP 默认直连下载、24 小时刷新。本服务不访问用户输入的规则集 URL，实际内容由 Mihomo 加载。
- 手写规则保持原优先级；快捷 providers 合并到 `custom_rule_providers` 末尾，顺序为 `proxy_rules → direct_rules → group_rules`，在 WG / SSH 之后、内置规则之前。`config_overrides` 仍最后应用，能显式替换整个规则列表。
- Web 的“插入已有组或新建组”和“外部规则集”目标框均可填写新组名，无需另写 `local_proxy_groups`。YAML 编辑器也支持新语法的校验和补全。

`local_rules` 会放在规则最前面，适合临时覆盖模板规则：

```yaml
local_rules:
  - DOMAIN-SUFFIX,example.com,ai
  - IP-CIDR,192.0.2.0/24,DIRECT,no-resolve
```

## 空订阅行为

- 只有远程订阅：地区组自动选择匹配地区的订阅节点；无匹配节点的地区组拒绝连接。
- 只有手写节点：手写节点进入 `my_proxy`，可通过 `proxy` / `all_nodes` 使用；地区组拒绝连接。
- 两者都有：地区组只使用订阅节点，手写节点仍通过独立的 `my_proxy` 入口使用。
- 两者都没有：`my_proxy`、`proxy` 和默认规则兜底仍可回退到 `DIRECT`，但显式选择地区组时拒绝连接。

## 兼容说明

`default`、`my_proxy`、`all_nodes`、`domestic`、`other` 仍保留作为兼容入口。新配置建议使用 `proxy`、`final`、`china` 等简单名称。

模板已移除 Mihomo 已废弃的顶层 `global-client-fingerprint`。协议相关的 `client-fingerprint` 应放在具体手写节点中，订阅节点则由订阅内容提供。
