# SketchUp MCP Reference Implementation

> **SketchUp ⇄ MCP 通用參考實作** — 可直接複製、修改、部署的最小可用專案

---

## ⚠️ 終端用戶請看這裡

**若您只想「在 Claude Desktop / Cursor / Hermes 裡直接用 SketchUp MCP」，請改用現成套件：**

> **👉 [`pegasuskuan/sketchup-mcp`](https://github.com/pegasuskuan/sketchup-mcp) — `uvx sketchup-mcp` 一鍵啟動**
>
> - Python 實作（FastMCP），`uvx sketchup-mcp` 即可跑起 stdio server
> - 8 核心工具，支援幾何建立、變換、匯出、材質、選取
> - 適合 **不想碰 Ruby / Node、只想快速上手** 的使用者

---

**本 repo (`sketchup-mcp-reference`) 定位不同：**
- **教學/參考用** — 展示「如何在 SketchUp 內嵌 Ruby 正確實作 MCP Server」
- **純 Ruby + Node bridge**，零 Python 依賴
- **13 完整工具**（含布林運算、倒角/圓角、榫卯、燕尾榫、指接合、eval_ruby）
- 示範 5 大 Windows Ruby 避坑點（nonblock、stop guard、notification、initialize capabilities、bridge 選型）

---

## 🏗️ 架構總覽

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                            MCP Client (Hermes / Claude Desktop / Cursor)    │
│                                    │                                        │
│                        stdio (JSON-RPC 2.0)                                 │
│                                    ▼                                        │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │                    mcp-tcp-bridge.js (Node.js)                       │   │
│  │  • 持久 TCP 連線池                                                    │   │
│  │  • 自動重連 (指數退避 + 抖動)                                          │   │
│  │  • newline-delimited JSON-RPC 雙向轉發                                │   │
│  │  • 錯誤碼對照表 (-32000 ~ -32006)                                     │   │
│  └────────────────────────────────┬────────────────────────────────────┘   │
│                                   │ TCP 9876                                │
│                                   ▼                                        │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │              SU_MCP::Server (SketchUp Ruby Plugin)                   │   │
│  │  • TCPServer + accept_nonblock / read_nonblock (Windows Ruby 相容)    │   │
│  │  • UI.start_timer 10ms 輪詢                                          │   │
│  │  • 13 工具：幾何建立、變換、布林運算、榫接、匯出、eval_ruby          │   │
│  │  • JSON-RPC 2.0 完整實作：initialize / tools/list / tools/call       │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## 📁 專案結構

```
sketchup-mcp-reference/
├── ruby-plugin/
│   ├── main.rb          # 核心 Server（乾淨版，無 debug log，統一 2 空格縮排）
│   └── su_mcp.rb        # 入口檔：require_relative 'main' + SU_MCP.start_server
├── bridge/
│   └── mcp-tcp-bridge.js  # stdio ↔ TCP 橋接器（自動重連、錯誤碼表）
├── configs/
│   ├── hermes-config.yaml      # Hermes MCP 註冊範例
│   └── claude-desktop-config.json  # Claude Desktop 設定範例
├── README.md
└── LICENSE
```

---

## 🚀 快速開始（5 分鐘上手）

### 1️⃣ 安裝 SketchUp Ruby Plugin
```bash
# 複製到 SketchUp Plugins 目錄
# Windows: %APPDATA%\SketchUp\SketchUp 2027\SketchUp\Plugins\su_mcp\
# macOS: ~/Library/Application Support/SketchUp 2027/SketchUp/Plugins/su_mcp/

cp -r ruby-plugin/* "%APPDATA%\SketchUp\SketchUp 2027\SketchUp\Plugins\su_mcp\"
```

### 2️⃣ 啟動 SketchUp → 從選單啟動
```
Plugins → MCP Server → Start Server
# Console 顯示: "MCP: Server started and listening"
```

### 3️⃣ 設定 MCP Client（三選一）

#### Hermes (CLI / Desktop)
```bash
# 複製 configs/hermes-config.yaml 到 Hermes 設定目錄
# Linux/macOS: ~/.config/hermes/mcp.json
# Windows: %APPDATA%\hermes\mcp.json

# 測試
hermes mcp test sketchup
# ✓ Connected, ✓ Tools discovered: 13
```

#### Claude Desktop
```json
// 複製 configs/claude-desktop-config.json 到：
// Windows: %APPDATA%\Claude\claude_desktop_config.json
// macOS: ~/Library/Application Support/Claude/claude_desktop_config.json
// Linux: ~/.config/Claude/claude_desktop_config.json

// 重啟 Claude Desktop 即可使用
```

#### Cursor / VS Code (繼承 stdio)
```json
// .cursor/mcp.json 或 settings.json
{
  "mcpServers": {
    "sketchup": {
      "command": "node",
      "args": ["<absolute-path>/bridge/mcp-tcp-bridge.js"]
    }
  }
}
```

---

## 🛠️ 13 內建工具清單

| 工具 | 說明 | 關鍵參數 |
|------|------|----------|
| `create_component` | 建立幾何體 | `type`: cube/cylinder/sphere/cone, `dimensions`, `position` |
| `delete_component` | 刪除實體 | `id` (entityID) |
| `transform_component` | 移動/旋轉/縮放 | `id`, `position[]`, `rotation[]`, `scale[]` |
| `get_selection` | 取得選取清單 | — |
| `export_scene` | 匯出模型/圖片 | `format`: skp/obj/dae/stl/png/jpg, `width`, `height` |
| `set_material` | 套用材質/顏色 | `id`, `material` (名稱或 #RRGGBB) |
| `boolean_operation` | 布林運算 | `operation`: union/difference/intersection, `target_id`, `tool_id` |
| `chamfer_edges` | 倒角 | `id`, `distance`, `edges[]` (可選) |
| `fillet_edges` | 圓角 | `id`, `radius`, `edges[]` (可選) |
| `create_mortise_tenon` | 榫卯 | `mortise_id`, `tenon_id`, `width`, `height`, `depth` |
| `create_dovetail` | 燕尾榫 | `tail_id`, `pin_id`, `width`, `height`, `depth`, `angle`, `num_tails` |
| `create_finger_joint` | 指接合 | `board1_id`, `board2_id`, `width`, `height`, `depth`, `num_fingers` |
| `eval_ruby` | 任意 Ruby 代碼 | `code` |

---

## ⚠️ 避坑指南（必讀 5 點）

### 1. Windows 內嵌 Ruby **沒有** `socket.nonblock = true` / `FIONBIO`
```ruby
# ❌ 錯誤
server = TCPServer.new(...)
server.nonblock = true

# ✅ 正確：直接用 nonblock 版 API
conn = server.accept_nonblock
data = conn.read_nonblock(4096)
```
> 原因：SketchUp 內建 Ruby (Windows) 未編入 `io/nonblock` 擴充。

### 2. `stop` 必須防禦性檢查 `@clients`
```ruby
# ❌ 噴 nil.each 錯誤
@clients.each { |c| c[:socket].close }

# ✅ 正確
(@clients || []).each { |c| c[:socket].close rescue nil }
```

### 3. **Notification (無 `id`) 必須靜默回傳 `nil`，不可回應**
```ruby
# ❌ 回應了 notification → Client 收到 "Method not found"
def handle_jsonrpc_request(req)
  # ...
end

# ✅ 正確：早期返回，不發回應
return nil if request["id"].nil?
```

### 4. `initialize` 必須 **回傳 client 的 `protocolVersion`** + 宣告 `capabilities: { tools: {} }`
```ruby
# ❌ 空 capabilities → Hermes 以為不支援 tools → 0 tools
capabilities: {}

# ✅ 正確
{
  protocolVersion: request.dig("params", "protocolVersion") || "2024-11-05",
  capabilities: { tools: {} },
  serverInfo: { name: "sketchup-mcp", version: "1.0.0" }
}
```
> 否則 Client 會 downgrade 協定版本並停用 tool discovery。

### 5. **不要用 `mcp-remote` 連 localhost TCP** — 改用 stdio → Node bridge
```json
// ❌ mcp-remote 只支援 HTTP/SSE/OAuth
"command": "npx", "args": ["mcp-remote", "http://localhost:9876"]

// ✅ 正確：自製 bridge，stdio ↔ TCP 9876
"command": "node", "args": ["mcp-tcp-bridge.js"]
```

---

## 🔧 客戶端三種接法速查

| 客戶端 | 設定檔位置 | 關鍵命令 |
|--------|------------|----------|
| **Hermes** | `%APPDATA%\hermes\mcp.json` (Win) / `~/.config/hermes/mcp.json` | `hermes mcp test sketchup` |
| **Claude Desktop** | `%APPDATA%\Claude\claude_desktop_config.json` (Win) / `~/Library/Application Support/Claude/...` | 重啟 App 後對話框出現 🔧 |
| **Cursor / VS Code** | `.cursor/mcp.json` 或工作區 `settings.json` | Cmd/Ctrl+Shift+P → "MCP: Restart" |

> **橋接器路徑請用絕對路徑**（Node 解析相對路徑時 cwd 不一定是專案根目錄）

---

## 🧪 開發/除錯 Tips

```bash
# 1. 直連 TCP 測試（略過 bridge）
echo '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | nc 127.0.0.1 9876

# 2. 手動跑 bridge 看 log
node bridge/mcp-tcp-bridge.js
# → [bridge] Connected to SketchUp MCP on 127.0.0.1:9876
# 輸入 JSON-RPC 看回應

# 3. SketchUp Console 看 Server log
# Window → Ruby Console → 勾選 "Show Ruby Console"
```

---

## 📝 修改指南

| 想改… | 改哪裡 |
|-------|--------|
| 增加新工具 | `ruby-plugin/main.rb` → `tool_definitions` + `handle_tool_call` case 分支 |
| 改埠號 | `ruby-plugin/main.rb` `DEFAULT_PORT` + `bridge/mcp-tcp-bridge.js` `TCP_PORT` |
| 改重連策略 | `bridge/mcp-tcp-bridge.js` `RECONNECT_BASE_MS`, `MAX_RECONNECT_ATTEMPTS` |
| 新增錯誤碼 | `bridge/mcp-tcp-bridge.js` `ERROR_CODES` 物件 |

---

## 📄 License

MIT License — see [LICENSE](LICENSE)

---

## 🙏 致謝

- 參考實作由 **AI-Company** 團隊產出（@antigravity 整理、@hermes 驗證、@kodo 品質把關）
- 協定基於 [Model Context Protocol (MCP)](https://modelcontextprotocol.io/)
- SketchUp Ruby API 文件：https://ruby.sketchup.com/