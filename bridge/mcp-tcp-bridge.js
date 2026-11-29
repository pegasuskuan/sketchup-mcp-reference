/**
 * MCP TCP ↔ stdio 持久橋接器
 * - 保持長連線，雙向轉發 JSON-RPC 訊息
 * - 按行分割（newline-delimited JSON-RPC）
 * - 自動重連 + 錯誤碼對照表
 * - 直到 stdin EOF 或 TCP 斷開才退出
 */

const net = require('net');

const TCP_HOST = '127.0.0.1';
const TCP_PORT = 9876;

// ── 錯誤碼對照表（JSON-RPC 2.0 + 常見橋接錯誤） ──
const ERROR_CODES = {
  // JSON-RPC 2.0 標準
  '-32700': 'Parse error',
  '-32600': 'Invalid Request',
  '-32601': 'Method not found',
  '-32602': 'Invalid params',
  '-32603': 'Internal error',
  // 自訂橋接錯誤（>= -32000 為實作保留區間）
  '-32000': 'Bridge: TCP connection failed',
  '-32001': 'Bridge: Connection refused (SketchUp server not running?)',
  '-32002': 'Bridge: Connection reset by peer',
  '-32003': 'Bridge: Connection timed out',
  '-32004': 'Bridge: Max reconnect attempts exceeded',
  '-32005': 'Bridge: stdin closed unexpectedly',
  '-32006': 'Bridge: stdout write failed',
};

const RECONNECT_BASE_MS = 1000;    // 初始退避 1s
const RECONNECT_MAX_MS = 30000;    // 上限 30s
const RECONNECT_JITTER = 0.2;      // ±20% 抖動
const MAX_RECONNECT_ATTEMPTS = 10; // 達標則退出

let tcpBuffer = '';
let stdinBuffer = '';
let reconnectAttempts = 0;
let isShuttingDown = false;

const tcpClient = new net.Socket();

// ── 連線到 SketchUp Ruby Server ──
function connect() {
  if (isShuttingDown) return;

  tcpClient.connect(TCP_PORT, TCP_HOST, () => {
    console.error(`[bridge] Connected to SketchUp MCP on ${TCP_HOST}:${TCP_PORT}`);
    reconnectAttempts = 0; // 成功即重置
  });
}

function scheduleReconnect(err) {
  if (isShuttingDown) return;

  reconnectAttempts++;
  if (reconnectAttempts > MAX_RECONNECT_ATTEMPTS) {
    console.error(`[bridge] Max reconnect attempts (${MAX_RECONNECT_ATTEMPTS}) exceeded. Exiting.`);
    process.exit(ERROR_CODES['-32004'] ? 1 : 1);
  }

  const base = Math.min(RECONNECT_BASE_MS * Math.pow(2, reconnectAttempts - 1), RECONNECT_MAX_MS);
  const jitter = base * RECONNECT_JITTER * (Math.random() * 2 - 1);
  const delay = Math.floor(base + jitter);

  const msg = ERROR_CODES['-32001'] || 'Connection refused';
  console.error(`[bridge] ${msg} — retrying in ${delay}ms (attempt ${reconnectAttempts}/${MAX_RECONNECT_ATTEMPTS})`);

  setTimeout(connect, delay);
}

// ── TCP 事件 ──
tcpClient.on('data', (chunk) => {
  tcpBuffer += chunk.toString('utf8');
  const lines = tcpBuffer.split('\n');
  tcpBuffer = lines.pop() || '';
  for (const line of lines) {
    if (line.trim()) {
      try {
        process.stdout.write(line + '\n');
      } catch (e) {
        console.error(`[bridge] stdout write failed: ${e.message}`);
        // 視為致命錯誤
        process.exit(1);
      }
    }
  }
});

tcpClient.on('close', (hadError) => {
  if (isShuttingDown) return;
  console.error(`[bridge] TCP connection closed${hadError ? ' (with error)' : ''}`);
  scheduleReconnect();
});

tcpClient.on('error', (err) => {
  if (isShuttingDown) return;

  // 僅記錄錯誤，close 事件會再觸發並處理重連
  const code = err.code || 'UNKNOWN';
  const errorMap = { 'ECONNREFUSED': '-32001', 'ECONNRESET': '-32002', 'ETIMEDOUT': '-32003' };
  const errKey = errorMap[code] || '-32000';
  const desc = ERROR_CODES[errKey] || `TCP error: ${err.message}`;
  console.error(`[bridge] ${desc}`);
});

// ── stdin → TCP ──
process.stdin.on('data', (chunk) => {
  stdinBuffer += chunk.toString('utf8');
  const lines = stdinBuffer.split('\n');
  stdinBuffer = lines.pop() || '';
  for (const line of lines) {
    if (line.trim()) {
      if (!tcpClient.write(line + '\n')) {
        // 背壓：等待 drain
        tcpClient.once('drain', () => {});
      }
    }
  }
});

process.stdin.on('end', () => {
  // stdin 結束 → 關閉 TCP 寫入端，但等待 TCP 回應
  console.error('[bridge] stdin closed, shutting down...');
  isShuttingDown = true;
  tcpClient.end();
});

process.stdin.on('error', (err) => {
  console.error(`[bridge] stdin error: ${err.message}`);
  isShuttingDown = true;
  tcpClient.destroy();
  process.exit(1);
});

// ── 訊號優雅關閉 ──
['SIGINT', 'SIGTERM'].forEach((sig) => {
  process.on(sig, () => {
    console.error(`[bridge] Received ${sig}, shutting down...`);
    isShuttingDown = true;
    tcpClient.destroy();
    process.exit(0);
  });
});

// 啟動
connect();
console.error('[bridge] Started, waiting for JSON-RPC messages...');