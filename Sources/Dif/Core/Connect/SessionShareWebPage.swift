import Foundation

/// Self-contained single-page HTML/CSS/JS web client for LAN Session Share (`/share`).
/// Zero external CDN dependencies so it works completely offline on any local area network.
enum SessionShareWebPage {
    static let htmlData: Data = Data(html.utf8)

    static let html: String = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
<title>DiffCode · 共享会话</title>
<style>
  :root {
    --bg: #f6f7f9;
    --surface: #ffffff;
    --surface-2: #f1f3f6;
    --border: rgba(15, 23, 42, 0.09);
    --text: #111827;
    --text-2: #4b5563;
    --text-3: #8b95a5;
    --accent: #2563eb;
    --accent-soft: rgba(37, 99, 235, 0.10);
    --user-bubble: #eff6ff;
    --guest-bubble: #f5f3ff;
    --guest-border: rgba(124, 58, 237, 0.24);
    --guest-accent: #7c3aed;
    --warn: #d97706;
    --warn-soft: rgba(217, 119, 6, 0.12);
    --danger: #dc2626;
    --danger-soft: rgba(220, 38, 38, 0.10);
    --ok: #16a34a;
    --ok-soft: rgba(22, 163, 74, 0.12);
    --code-bg: #0f172a;
    --code-text: #e2e8f0;
    --shadow: 0 8px 28px rgba(15, 23, 42, 0.08);
    --radius: 14px;
  }
  @media (prefers-color-scheme: dark) {
    :root:not([data-theme="light"]) {
      --bg: #0e1015;
      --surface: #161922;
      --surface-2: #1d212d;
      --border: rgba(255, 255, 255, 0.09);
      --text: #f3f4f6;
      --text-2: #a8b3c4;
      --text-3: #6c778b;
      --accent: #60a5fa;
      --accent-soft: rgba(96, 165, 250, 0.15);
      --user-bubble: #1b2436;
      --guest-bubble: #231c35;
      --guest-border: rgba(167, 139, 250, 0.30);
      --guest-accent: #a78bfa;
      --warn: #fbbf24;
      --warn-soft: rgba(251, 191, 36, 0.14);
      --danger: #f87171;
      --danger-soft: rgba(248, 113, 113, 0.14);
      --ok: #4ade80;
      --ok-soft: rgba(74, 222, 128, 0.14);
      --code-bg: #0b0e14;
      --code-text: #e5e7eb;
      --shadow: 0 12px 36px rgba(0, 0, 0, 0.45);
    }
  }
  :root[data-theme="dark"] {
    --bg: #0e1015;
    --surface: #161922;
    --surface-2: #1d212d;
    --border: rgba(255, 255, 255, 0.09);
    --text: #f3f4f6;
    --text-2: #a8b3c4;
    --text-3: #6c778b;
    --accent: #60a5fa;
    --accent-soft: rgba(96, 165, 250, 0.15);
    --user-bubble: #1b2436;
    --guest-bubble: #231c35;
    --guest-border: rgba(167, 139, 250, 0.30);
    --guest-accent: #a78bfa;
    --warn: #fbbf24;
    --warn-soft: rgba(251, 191, 36, 0.14);
    --danger: #f87171;
    --danger-soft: rgba(248, 113, 113, 0.14);
    --ok: #4ade80;
    --ok-soft: rgba(74, 222, 128, 0.14);
    --code-bg: #0b0e14;
    --code-text: #e5e7eb;
    --shadow: 0 12px 36px rgba(0, 0, 0, 0.45);
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; height: 100%;
    background: var(--bg); color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Segoe UI", Roboto, sans-serif;
    font-size: 14px; line-height: 1.6;
    -webkit-font-smoothing: antialiased;
  }
  button { font: inherit; cursor: pointer; }
  .hidden { display: none !important; }

  /* Center Join / Error Cards */
  .center-wrap {
    min-height: 100%; display: flex; align-items: center; justify-content: center;
    padding: 24px;
  }
  .card {
    width: 100%; max-width: 420px; background: var(--surface);
    border: 1px solid var(--border); border-radius: 18px;
    padding: 28px 26px; box-shadow: var(--shadow);
  }
  .brand {
    display: flex; align-items: center; gap: 10px; margin-bottom: 14px;
    font-weight: 700; font-size: 16px;
  }
  .brand-dot {
    width: 10px; height: 10px; border-radius: 50%; background: var(--accent);
    box-shadow: 0 0 0 4px var(--accent-soft);
  }
  .card h1 { font-size: 18px; margin: 0 0 6px; line-height: 1.35; }
  .card p { margin: 0 0 16px; color: var(--text-2); font-size: 13px; }
  .input-row { display: flex; flex-direction: column; gap: 8px; margin-bottom: 14px; }
  .input-row label { font-size: 12px; font-weight: 600; color: var(--text-2); }
  .text-input {
    width: 100%; padding: 10px 12px; border-radius: 10px;
    border: 1px solid var(--border); background: var(--surface-2); color: var(--text);
    font-size: 14px; outline: none;
  }
  .text-input:focus { border-color: var(--accent); box-shadow: 0 0 0 3px var(--accent-soft); }
  .primary-btn {
    width: 100%; padding: 10px 16px; border: none; border-radius: 10px;
    background: var(--accent); color: #fff; font-weight: 600; font-size: 14px;
    transition: opacity .15s ease;
  }
  .primary-btn:hover { opacity: 0.92; }
  .primary-btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .error-banner {
    margin-top: 10px; padding: 9px 12px; border-radius: 9px;
    background: var(--danger-soft); color: var(--danger); font-size: 12.5px;
  }
  .hint-list {
    margin: 14px 0 0; padding: 12px 14px; border-radius: 10px;
    background: var(--surface-2); font-size: 12px; color: var(--text-2);
  }
  .hint-list div + div { margin-top: 5px; }

  /* Main App Layout */
  .app {
    display: flex; flex-direction: column; height: 100%;
  }
  .topbar {
    flex: 0 0 auto; display: flex; align-items: center; justify-content: space-between;
    gap: 12px; padding: 11px 18px;
    background: var(--surface); border-bottom: 1px solid var(--border);
    position: sticky; top: 0; z-index: 20;
  }
  .topbar-left { display: flex; align-items: center; gap: 10px; min-width: 0; }
  .live-dot {
    width: 8px; height: 8px; border-radius: 50%; flex: 0 0 auto;
    background: var(--ok); box-shadow: 0 0 0 3px var(--ok-soft);
  }
  .live-dot.reconnecting { background: var(--warn); box-shadow: 0 0 0 3px var(--warn-soft); }
  .live-dot.ended { background: var(--danger); box-shadow: 0 0 0 3px var(--danger-soft); }
  .thread-title {
    font-weight: 650; font-size: 14.5px; white-space: nowrap;
    overflow: hidden; text-overflow: ellipsis;
  }
  .topbar-right { display: flex; align-items: center; gap: 8px; flex: 0 0 auto; flex-wrap: wrap; }
  .pill {
    display: inline-flex; align-items: center; gap: 5px;
    padding: 3px 9px; border-radius: 999px; font-size: 11.5px; font-weight: 550;
    background: var(--surface-2); color: var(--text-2); border: 1px solid var(--border);
  }
  .pill.permanent { color: var(--ok); background: var(--ok-soft); border-color: transparent; }
  .pill.risk { color: var(--accent); background: var(--accent-soft); border-color: transparent; }
  .icon-btn {
    border: 1px solid var(--border); background: var(--surface-2); color: var(--text-2);
    border-radius: 9px; padding: 4px 9px; font-size: 12px;
  }
  .icon-btn:hover { color: var(--text); }

  /* Timeline */
  .timeline-scroll {
    flex: 1 1 auto; overflow-y: auto; padding: 20px 16px 28px;
  }
  .timeline {
    max-width: 840px; margin: 0 auto; display: flex; flex-direction: column; gap: 18px;
  }
  .empty-state {
    text-align: center; color: var(--text-3); padding: 48px 16px; font-size: 13.5px;
  }
  .turn { display: flex; flex-direction: column; gap: 10px; }
  .msg-row { display: flex; flex-direction: column; gap: 6px; }
  .msg-row.user { align-items: flex-end; }
  .msg-row.assistant { align-items: flex-start; }

  .user-bubble {
    max-width: min(86%, 680px);
    background: var(--user-bubble); border: 1px solid var(--border);
    border-radius: 16px 16px 4px 16px; padding: 10px 14px;
    white-space: pre-wrap; word-break: break-word;
  }
  .user-bubble.guest {
    background: var(--guest-bubble); border-color: var(--guest-border);
  }
  .sender-tag {
    display: inline-flex; align-items: center; gap: 5px;
    font-size: 11px; font-weight: 600; color: var(--guest-accent);
    margin-bottom: 4px;
  }
  .att-grid {
    display: flex; flex-wrap: wrap; gap: 8px; margin-top: 8px;
  }
  .att-thumb {
    width: 116px; height: 88px; object-fit: cover; border-radius: 9px;
    border: 1px solid var(--border); cursor: zoom-in; background: var(--surface-2);
  }

  .assistant-box {
    width: 100%; background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 14px 16px;
    display: flex; flex-direction: column; gap: 10px;
  }
  .assistant-meta {
    display: flex; align-items: center; justify-content: space-between;
    font-size: 11.5px; color: var(--text-3);
  }
  .running-badge {
    display: inline-flex; align-items: center; gap: 6px; color: var(--accent); font-weight: 600;
  }
  .pulse {
    width: 7px; height: 7px; border-radius: 50%; background: var(--accent);
    animation: pulse 1.2s infinite ease-in-out;
  }
  @keyframes pulse { 0%,100% { opacity: 0.3; transform: scale(0.85);} 50% { opacity: 1; transform: scale(1.1);} }

  /* Collapsible Thinking & Tools */
  details.block {
    border: 1px solid var(--border); border-radius: 10px;
    background: var(--surface-2); overflow: hidden;
  }
  details.block > summary {
    padding: 7px 11px; cursor: pointer; font-size: 12px; font-weight: 600;
    color: var(--text-2); list-style: none; display: flex; align-items: center;
    justify-content: space-between; gap: 8px; user-select: none;
  }
  details.block > summary::-webkit-details-marker { display: none; }
  .summary-left { display: flex; align-items: center; gap: 7px; min-width: 0; }
  .summary-title { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .status-chip {
    font-size: 10.5px; padding: 1px 7px; border-radius: 999px; font-weight: 600;
    background: var(--surface); color: var(--text-2); border: 1px solid var(--border);
  }
  .status-chip.ok { color: var(--ok); background: var(--ok-soft); border-color: transparent; }
  .status-chip.err { color: var(--danger); background: var(--danger-soft); border-color: transparent; }
  .status-chip.run { color: var(--accent); background: var(--accent-soft); border-color: transparent; }

  .block-body {
    padding: 9px 12px; border-top: 1px solid var(--border);
    font-size: 12.5px; color: var(--text-2);
    white-space: pre-wrap; word-break: break-word;
    max-height: 360px; overflow: auto;
  }
  .block-body.mono {
    font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    font-size: 12px; line-height: 1.5;
  }
  .tool-label {
    font-size: 10.5px; font-weight: 700; text-transform: uppercase;
    letter-spacing: 0.04em; color: var(--text-3); margin: 6px 0 3px;
  }
  .tool-label:first-child { margin-top: 0; }

  /* Grouped Activity Cluster (Collapsed Tool Calls & Thinking) */
  details.activity-group {
    border: 1px solid var(--border); border-radius: 11px;
    background: var(--surface-2); overflow: hidden;
  }
  details.activity-group > summary {
    padding: 8px 11px; cursor: pointer; font-size: 12px; font-weight: 600;
    color: var(--text-2); list-style: none; display: flex; align-items: center;
    justify-content: space-between; gap: 8px; user-select: none;
  }
  details.activity-group > summary::-webkit-details-marker { display: none; }
  details.activity-group > summary:hover { color: var(--text); }
  .activity-caret {
    display: inline-block; font-size: 10px; color: var(--text-3);
    transition: transform .15s ease;
  }
  details.activity-group[open] > summary .activity-caret { transform: rotate(90deg); }
  .activity-group-body {
    padding: 8px 10px 10px; border-top: 1px solid var(--border);
    display: flex; flex-direction: column; gap: 6px;
    background: var(--surface);
  }
  .activity-group-body details.block {
    background: var(--surface-2);
  }

  /* History Lazy-Load Banner & Scroll-to-Bottom Button */
  .history-banner {
    display: flex; align-items: center; justify-content: center; gap: 8px;
    padding: 4px 0 8px;
  }
  .history-btn {
    border: 1px solid var(--border); background: var(--surface); color: var(--text-2);
    border-radius: 999px; padding: 5px 14px; font-size: 12px; font-weight: 550;
    display: inline-flex; align-items: center; gap: 6px;
    box-shadow: 0 2px 8px rgba(0,0,0,0.04);
  }
  .history-btn:hover { color: var(--text); border-color: var(--accent); }
  .history-btn:disabled { opacity: 0.65; cursor: default; }
  .scroll-bottom-btn {
    position: fixed; right: 22px; bottom: 104px; z-index: 30;
    border: 1px solid var(--border); background: var(--surface); color: var(--text);
    border-radius: 999px; padding: 7px 13px; font-size: 12px; font-weight: 600;
    box-shadow: var(--shadow); display: inline-flex; align-items: center; gap: 5px;
    transition: opacity .15s ease, transform .15s ease;
  }
  .scroll-bottom-btn:hover { border-color: var(--accent); color: var(--accent); }

  /* Changed Files Summary (diff stripped) */
  .files-strip {
    display: flex; flex-wrap: wrap; gap: 6px; padding-top: 4px;
    border-top: 1px dashed var(--border);
  }
  .file-chip {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 3px 8px; border-radius: 7px; font-size: 11.5px;
    background: var(--surface-2); border: 1px solid var(--border); color: var(--text-2);
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  }
  .stat-add { color: var(--ok); font-weight: 600; }
  .stat-del { color: var(--danger); font-weight: 600; }

  /* Markdown */
  .md { word-break: break-word; }
  .md p { margin: 0 0 9px; }
  .md p:last-child { margin-bottom: 0; }
  .md h1, .md h2, .md h3, .md h4 { margin: 14px 0 6px; line-height: 1.35; }
  .md h1 { font-size: 18px; } .md h2 { font-size: 16px; } .md h3 { font-size: 14.5px; }
  .md ul, .md ol { margin: 6px 0 10px 20px; padding: 0; }
  .md li { margin: 3px 0; }
  .md li > ul, .md li > ol { margin: 4px 0 4px 18px; }
  .md li > p { margin: 4px 0; }
  .md blockquote {
    margin: 8px 0; padding: 6px 12px; border-left: 3px solid var(--accent);
    background: var(--surface-2); border-radius: 0 8px 8px 0; color: var(--text-2);
  }
  .md code.inline {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px;
    padding: 1.5px 5px; border-radius: 5px; background: var(--surface-2);
    border: 1px solid var(--border);
  }
  .code-wrap {
    margin: 10px 0; border-radius: 10px; overflow: hidden;
    background: var(--code-bg); color: var(--code-text); border: 1px solid var(--border);
  }
  .code-head {
    display: flex; align-items: center; justify-content: space-between;
    padding: 5px 10px; background: rgba(255,255,255,0.05);
    font-size: 11px; color: #94a3b8;
  }
  .copy-btn {
    border: none; background: rgba(255,255,255,0.10); color: #e2e8f0;
    border-radius: 6px; padding: 2px 8px; font-size: 11px;
  }
  .copy-btn:hover { background: rgba(255,255,255,0.2); }
  .code-wrap pre {
    margin: 0; padding: 11px 13px; overflow-x: auto;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px; line-height: 1.5;
  }
  .md .table-wrap {
    width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch;
    margin: 10px 0; border: 1px solid var(--border); border-radius: 9px;
    background: var(--surface);
  }
  .md table { border-collapse: collapse; width: 100%; font-size: 13px; }
  .md th, .md td {
    border-bottom: 1px solid var(--border); border-right: 1px solid var(--border);
    padding: 7px 10px; text-align: left; vertical-align: top;
  }
  .md th:last-child, .md td:last-child { border-right: none; }
  .md tbody tr:last-child td { border-bottom: none; }
  .md th { background: var(--surface-2); font-weight: 600; white-space: nowrap; }
  .md tbody tr:nth-child(even) td { background: rgba(127, 127, 127, 0.03); }
  .md a { color: var(--accent); text-decoration: none; }
  .md a:hover { text-decoration: underline; }

  .status-note {
    padding: 7px 10px; border-radius: 8px; font-size: 12px;
    background: var(--surface-2); color: var(--text-2);
  }
  .status-note.err { background: var(--danger-soft); color: var(--danger); }

  /* Structured Question Form Card (Read-only Preview) */
  .qform-card {
    border: 1px solid var(--border); border-radius: 12px;
    background: var(--surface-2); overflow: hidden;
  }
  .qform-card.pending {
    border-color: rgba(217, 119, 6, 0.45);
  }
  .qform-head {
    display: flex; align-items: center; justify-content: space-between; gap: 10px;
    padding: 9px 12px; border-bottom: 1px solid var(--border);
    background: var(--surface);
  }
  .qform-head-title {
    display: flex; align-items: center; gap: 7px; font-weight: 650; font-size: 13px; min-width: 0;
  }
  .qform-detail {
    padding: 7px 12px 0; font-size: 12px; color: var(--text-2);
  }
  .qform-list {
    padding: 10px 12px; display: flex; flex-direction: column; gap: 10px;
  }
  .qform-item {
    padding: 10px 11px; border-radius: 9px; background: var(--surface);
    border: 1px solid var(--border); display: flex; flex-direction: column; gap: 7px;
  }
  .qform-q-head {
    display: flex; align-items: baseline; gap: 6px; flex-wrap: wrap;
  }
  .qform-q-idx {
    font-size: 11px; font-weight: 700; color: var(--accent);
    background: var(--accent-soft); padding: 1px 6px; border-radius: 999px;
  }
  .qform-q-tag {
    font-size: 10.5px; color: var(--text-3); background: var(--surface-2);
    border: 1px solid var(--border); padding: 1px 6px; border-radius: 999px;
  }
  .qform-q-text {
    font-weight: 600; font-size: 13px; color: var(--text);
  }
  .qform-opts {
    display: flex; flex-direction: column; gap: 5px;
  }
  .qform-opt {
    display: flex; align-items: flex-start; gap: 8px; width: 100%; text-align: left;
    padding: 7px 10px; border-radius: 8px; border: 1px solid var(--border);
    background: var(--surface-2); font-size: 12.5px; color: var(--text-2);
    transition: border-color .12s ease, background .12s ease;
  }
  .qform-opt.interactive { cursor: pointer; }
  .qform-opt.interactive:hover { border-color: var(--accent); color: var(--text); }
  .qform-opt.selected {
    border-color: var(--accent); background: var(--accent-soft); color: var(--text);
  }
  .qform-opt-mark {
    flex: 0 0 auto; font-size: 12px; line-height: 1.5; color: var(--text-3);
  }
  .qform-opt.selected .qform-opt-mark {
    color: var(--accent); font-weight: 700;
  }
  .qform-opt-desc {
    font-size: 11.5px; color: var(--text-3); margin-top: 2px;
  }
  .qform-custom-input {
    width: 100%; padding: 7px 10px; border-radius: 8px;
    border: 1px solid var(--border); background: var(--surface-2); color: var(--text);
    font: inherit; font-size: 12.5px; outline: none;
  }
  .qform-custom-input:focus {
    border-color: var(--accent); box-shadow: 0 0 0 2.5px var(--accent-soft);
  }
  .qform-custom-ans {
    padding: 6px 9px; border-radius: 8px; font-size: 12px;
    background: var(--ok-soft); color: var(--ok); font-weight: 550;
  }
  .qform-actions {
    display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
    padding: 8px 12px 10px; border-top: 1px dashed var(--border);
  }
  .qform-submit-btn {
    border: none; background: var(--accent); color: #fff;
    border-radius: 8px; padding: 6px 14px; font-weight: 600; font-size: 12.5px;
  }
  .qform-submit-btn:disabled { opacity: 0.48; cursor: not-allowed; }
  .qform-inline-err {
    margin: 0 12px 9px; padding: 7px 10px; border-radius: 8px;
    background: var(--danger-soft); color: var(--danger); font-size: 12px;
  }
  .qform-pending-list {
    padding: 0 12px 10px; display: flex; flex-direction: column; gap: 6px;
  }
  .qform-pending-row {
    padding: 8px 10px; border-radius: 8px; font-size: 12px;
    border: 1px dashed var(--guest-border); background: var(--guest-bubble);
  }
  .qform-pending-row.dismissed {
    border-color: var(--danger); background: var(--danger-soft); opacity: 0.75;
  }
  .qform-foot {
    padding: 6px 12px 8px; font-size: 11px; color: var(--text-3);
    border-top: 1px dashed var(--border);
  }

  /* Pending / Checking / Dismissed Guest Messages */
  .guest-queue {
    display: flex; flex-direction: column; gap: 8px; margin-top: 4px;
  }
  .guest-pending-bubble {
    align-self: flex-end; max-width: min(86%, 680px);
    border: 1.5px dashed var(--guest-border); background: var(--guest-bubble);
    border-radius: 14px; padding: 10px 13px;
  }
  .guest-pending-bubble.dismissed {
    opacity: 0.65; border-color: var(--danger); background: var(--danger-soft);
  }
  .pending-meta {
    display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
    font-size: 11.5px; margin-bottom: 5px;
  }
  .badge {
    padding: 1.5px 7px; border-radius: 999px; font-size: 11px; font-weight: 600;
  }
  .badge.checking { background: var(--accent-soft); color: var(--accent); }
  .badge.pending { background: var(--warn-soft); color: var(--warn); }
  .badge.dismissed { background: var(--danger-soft); color: var(--danger); }
  .pending-del-btn {
    margin-left: auto;
    border: 1px solid rgba(220, 38, 38, 0.35);
    background: transparent;
    color: var(--danger);
    border-radius: 999px;
    padding: 1px 8px;
    font-size: 11px;
    font-weight: 550;
    line-height: 1.5;
  }
  .pending-del-btn:hover { background: var(--danger-soft); border-color: var(--danger); }
  .pending-del-btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .risk-note {
    margin-top: 6px; font-size: 11.5px; color: var(--warn);
  }

  /* Composer */
  .composer-wrap {
    flex: 0 0 auto; background: var(--surface); border-top: 1px solid var(--border);
    padding: 11px 16px calc(12px + env(safe-area-inset-bottom, 0px));
  }
  .composer-inner {
    max-width: 840px; margin: 0 auto; display: flex; flex-direction: column; gap: 8px;
  }
  .preview-strip {
    display: flex; flex-wrap: wrap; gap: 8px;
  }
  .preview-item {
    position: relative; width: 64px; height: 64px; border-radius: 8px; overflow: hidden;
    border: 1px solid var(--border);
  }
  .preview-item img { width: 100%; height: 100%; object-fit: cover; }
  .preview-remove {
    position: absolute; top: 2px; right: 2px; width: 18px; height: 18px;
    border: none; border-radius: 50%; background: rgba(0,0,0,0.68); color: #fff;
    font-size: 11px; line-height: 18px; padding: 0;
  }
  .composer-box {
    display: flex; align-items: flex-end; gap: 8px;
    background: var(--surface-2); border: 1px solid var(--border);
    border-radius: 13px; padding: 8px 10px;
  }
  .composer-box:focus-within { border-color: var(--accent); box-shadow: 0 0 0 3px var(--accent-soft); }
  .composer-box.dragover { border-color: var(--accent); background: var(--accent-soft); }
  textarea#msgInput {
    flex: 1 1 auto; border: none; background: transparent; color: var(--text);
    resize: none; outline: none; font: inherit; max-height: 160px; min-height: 24px;
    line-height: 1.5; padding: 2px 0;
  }
  .attach-btn {
    border: none; background: transparent; color: var(--text-2);
    padding: 5px 7px; border-radius: 8px; font-size: 16px;
  }
  .attach-btn:hover { background: var(--surface); color: var(--text); }
  .send-btn {
    border: none; background: var(--accent); color: #fff;
    border-radius: 9px; padding: 6px 14px; font-weight: 600; font-size: 13px;
  }
  .send-btn:disabled { opacity: 0.45; cursor: not-allowed; }
  .composer-foot {
    display: flex; align-items: center; justify-content: space-between;
    gap: 10px; font-size: 11.5px; color: var(--text-3); flex-wrap: wrap;
  }

  /* Lightbox */
  .lightbox {
    position: fixed; inset: 0; background: rgba(0,0,0,0.82); z-index: 100;
    display: flex; align-items: center; justify-content: center; padding: 24px;
  }
  .lightbox img { max-width: 92vw; max-height: 90vh; border-radius: 10px; }
</style>
</head>
<body>

<div id="loadingView" class="center-wrap">
  <div class="card" style="text-align:center;">
    <div class="brand" style="justify-content:center;"><span class="brand-dot"></span><span>DiffCode 局域网共享</span></div>
    <p id="loadingText">正在连接共享会话…</p>
  </div>
</div>

<div id="endedView" class="center-wrap hidden">
  <div class="card">
    <div class="brand"><span class="brand-dot" style="background:var(--danger);box-shadow:0 0 0 4px var(--danger-soft);"></span><span>共享已不可用</span></div>
    <h1 id="endedTitle">链接已失效或已停止共享</h1>
    <p id="endedDesc">请向分享者重新获取有效的局域网共享链接。</p>
  </div>
</div>

<div id="joinView" class="center-wrap hidden">
  <div class="card">
    <div class="brand"><span class="brand-dot"></span><span>DiffCode 局域网共享</span></div>
    <h1 id="joinTitle">加入共享会话</h1>
    <p id="joinSubtitle">输入你的昵称即可实时查看会话并参与讨论。</p>
    <form id="joinForm">
      <div class="input-row">
        <label for="guestNameInput">你的昵称</label>
        <input id="guestNameInput" class="text-input" type="text" maxlength="40" placeholder="例如：老王 / Alex" autocomplete="nickname" required />
      </div>
      <button id="joinBtn" class="primary-btn" type="submit">进入会话</button>
      <div id="joinError" class="error-banner hidden"></div>
    </form>
    <div class="hint-list">
      <div>• 实时同步对话、思考过程与命令输出（代码修改 diff 已脱敏隐藏）。</div>
      <div id="joinPolicyHint">• 你发送的消息将按分享设置进行审核后发送给助手。</div>
    </div>
  </div>
</div>

<div id="appView" class="app hidden">
  <header class="topbar">
    <div class="topbar-left">
      <span id="liveDot" class="live-dot" title="实时连接中"></span>
      <span id="headerTitle" class="thread-title">共享会话</span>
    </div>
    <div class="topbar-right">
      <span id="expiryPill" class="pill"></span>
      <span id="policyPill" class="pill"></span>
      <span id="guestPill" class="pill"></span>
      <button id="themeBtn" class="icon-btn" type="button" title="切换深浅主题">🌓</button>
    </div>
  </header>

  <main id="timelineScroll" class="timeline-scroll">
    <div id="timeline" class="timeline"></div>
  </main>

  <button id="scrollBottomBtn" class="scroll-bottom-btn hidden" type="button">↓ 回到最新</button>

  <footer class="composer-wrap">
    <div class="composer-inner">
      <div id="previewStrip" class="preview-strip hidden"></div>
      <div id="composerBox" class="composer-box">
        <input id="fileInput" type="file" accept="image/png,image/jpeg,image/gif,image/webp" multiple class="hidden" />
        <button id="attachBtn" class="attach-btn" type="button" title="附带图片（也支持粘贴或拖拽）">🖼</button>
        <textarea id="msgInput" rows="1" maxlength="4000" placeholder="输入消息…（Enter 发送，Shift+Enter 换行，支持粘贴图片）"></textarea>
        <button id="sendBtn" class="send-btn" type="button">发送</button>
      </div>
      <div class="composer-foot">
        <span id="composerHint"></span>
        <span id="modelLabel"></span>
      </div>
      <div id="composerError" class="error-banner hidden" style="margin-top:0;"></div>
    </div>
  </footer>
</div>

<div id="lightbox" class="lightbox hidden"><img id="lightboxImg" alt="preview" /></div>

<script>
(() => {
  const $ = (id) => document.getElementById(id);

  // State
  let shareId = "";
  let shareSecret = "";
  let currentSnapshot = null;
  let eventSource = null;
  let pendingImages = []; // { name, mimeType, dataBase64, previewUrl }
  let openDetailsIds = new Set();
  let isSending = false;
  let expiryTimer = null;
  let questionDrafts = {}; // { [requestId]: { [questionId]: { selected: string[], custom: string } } }
  let questionSubmitting = {}; // { [requestId]: boolean }
  let questionErrors = {}; // { [requestId]: string }
  let loadedOlderTurns = [];
  let loadedStartIndex = null;
  let lastTotalTurnsCount = null;
  let lastVisibleTurnIds = [];
  let historyEpoch = 0;
  let needsHistoryResetOnNextSnapshot = false;
  let isLoadingOlder = false;
  let hasCompletedInitialScroll = false;

  // Theme toggle
  const savedTheme = localStorage.getItem("dif_share_theme");
  if (savedTheme === "dark" || savedTheme === "light") {
    document.documentElement.setAttribute("data-theme", savedTheme);
  }
  $("themeBtn").addEventListener("click", () => {
    const cur = document.documentElement.getAttribute("data-theme");
    const next = cur === "dark" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", next);
    localStorage.setItem("dif_share_theme", next);
  });

  // Lightbox
  $("lightbox").addEventListener("click", () => $("lightbox").classList.add("hidden"));
  function openLightbox(src) {
    $("lightboxImg").src = src;
    $("lightbox").classList.remove("hidden");
  }

  function showOnly(viewId) {
    for (const id of ["loadingView", "endedView", "joinView", "appView"]) {
      $(id).classList.toggle("hidden", id !== viewId);
    }
  }

  function parseLocationCredentials() {
    const url = new URL(window.location.href);
    const hash = (url.hash || "").replace(/^#/, "");
    if (hash.includes(".")) {
      const idx = hash.indexOf(".");
      shareId = hash.slice(0, idx).trim();
      shareSecret = hash.slice(idx + 1).trim();
      if (shareId) {
        try {
          sessionStorage.setItem("dif_share_secret_" + shareId, shareSecret);
        } catch (_) {}
        const cleanUrl = url.pathname + "?s=" + encodeURIComponent(shareId);
        window.history.replaceState(null, "", cleanUrl);
      }
    } else {
      shareId = (url.searchParams.get("s") || "").trim();
      if (shareId) {
        try {
          shareSecret = sessionStorage.getItem("dif_share_secret_" + shareId) || "";
        } catch (_) {}
      }
    }
  }

  async function init() {
    parseLocationCredentials();
    if (!shareId) {
      $("endedTitle").textContent = "缺少共享链接标识";
      $("endedDesc").textContent = "请使用完整的局域网共享链接打开本页面。";
      showOnly("endedView");
      return;
    }

    try {
      const resp = await fetch("/api/share/session?s=" + encodeURIComponent(shareId), {
        credentials: "same-origin",
        cache: "no-store"
      });
      const data = await resp.json().catch(() => ({}));
      if (resp.status === 404 || resp.status === 410) {
        $("endedDesc").textContent = data.error || "该共享链接已过期或已停止共享。";
        showOnly("endedView");
        return;
      }
      if (data.authenticated) {
        enterApp();
        return;
      }
      if (!shareSecret) {
        $("endedTitle").textContent = "需要完整邀请链接";
        $("endedDesc").textContent = "当前浏览器未加入该共享会话，请使用包含凭证的完整分享链接重新打开。";
        showOnly("endedView");
        return;
      }
      $("joinTitle").textContent = data.threadTitle ? "加入「" + data.threadTitle + "」" : "加入共享会话";
      $("joinPolicyHint").textContent = data.riskCheckEnabled
        ? "• 已开启 AI 风险验证：无风险消息自动发送，有风险消息将提示分享者确认。"
        : "• 当前为人工确认模式：你发出的消息将等待分享者确认后发送。";
      const lastNick = localStorage.getItem("dif_share_nickname") || "";
      if (lastNick) $("guestNameInput").value = lastNick;
      showOnly("joinView");
      $("guestNameInput").focus();
    } catch (err) {
      $("endedTitle").textContent = "无法连接到局域网主机";
      $("endedDesc").textContent = "请确认与分享者在同一局域网内，且 DiffCode 正在运行。";
      showOnly("endedView");
    }
  }

  $("joinForm").addEventListener("submit", async (e) => {
    e.preventDefault();
    const name = $("guestNameInput").value.trim();
    if (!name) return;
    $("joinBtn").disabled = true;
    $("joinError").classList.add("hidden");
    try {
      const resp = await fetch("/api/share/join", {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ shareId, secret: shareSecret, guestName: name })
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        $("joinError").textContent = data.error || "加入失败，请检查链接是否有效。";
        $("joinError").classList.remove("hidden");
        return;
      }
      localStorage.setItem("dif_share_nickname", name);
      enterApp();
    } catch (_) {
      $("joinError").textContent = "网络请求失败，请确认主机在线。";
      $("joinError").classList.remove("hidden");
    } finally {
      $("joinBtn").disabled = false;
    }
  });

  function enterApp() {
    showOnly("appView");
    connectSSE();
    if (expiryTimer) clearInterval(expiryTimer);
    expiryTimer = setInterval(updateExpiryPill, 15000);
  }

  function connectSSE() {
    if (eventSource) {
      eventSource.close();
      eventSource = null;
    }
    if (currentSnapshot) {
      needsHistoryResetOnNextSnapshot = true;
    }
    const dot = $("liveDot");
    dot.className = "live-dot reconnecting";
    const es = new EventSource("/api/share/stream?s=" + encodeURIComponent(shareId));
    eventSource = es;

    es.onopen = () => {
      dot.className = "live-dot";
    };
    es.addEventListener("snapshot", (ev) => {
      dot.className = "live-dot";
      try {
        const snap = JSON.parse(ev.data);
        applySnapshot(snap);
      } catch (_) {}
    });
    es.addEventListener("ended", () => {
      dot.className = "live-dot ended";
      es.close();
      $("endedTitle").textContent = "共享已结束";
      $("endedDesc").textContent = "分享者已关闭此链接或链接已到期。";
      showOnly("endedView");
    });
    es.onerror = () => {
      dot.className = "live-dot reconnecting";
      needsHistoryResetOnNextSnapshot = true;
    };
  }

  function updateExpiryPill() {
    if (!currentSnapshot) return;
    const pill = $("expiryPill");
    if (currentSnapshot.isPermanent || !currentSnapshot.expiresAt) {
      pill.textContent = "永久有效";
      pill.className = "pill permanent";
      return;
    }
    const ms = new Date(currentSnapshot.expiresAt).getTime() - Date.now();
    if (ms <= 0) {
      pill.textContent = "已过期";
      pill.className = "pill";
      return;
    }
    const mins = Math.ceil(ms / 60000);
    if (mins < 60) {
      pill.textContent = "剩余 " + mins + " 分钟";
    } else if (mins < 24 * 60) {
      pill.textContent = "剩余 " + Math.ceil(mins / 60) + " 小时";
    } else {
      pill.textContent = "剩余 " + Math.ceil(mins / (24 * 60)) + " 天";
    }
    pill.className = "pill";
  }

  function scrollToBottom(smooth) {
    const scrollEl = $("timelineScroll");
    if (!scrollEl) return;
    if (smooth && typeof scrollEl.scrollTo === "function") {
      scrollEl.scrollTo({ top: scrollEl.scrollHeight, behavior: "smooth" });
    } else {
      scrollEl.scrollTop = scrollEl.scrollHeight;
    }
    updateScrollBottomButton();
  }

  function updateScrollBottomButton() {
    const scrollEl = $("timelineScroll");
    const btn = $("scrollBottomBtn");
    if (!scrollEl || !btn) return;
    const distFromBottom = scrollEl.scrollHeight - scrollEl.scrollTop - scrollEl.clientHeight;
    btn.classList.toggle("hidden", distFromBottom < 360);
  }

  function getMergedTurns(snap) {
    const liveTurns = Array.isArray(snap.turns) ? snap.turns : [];
    if (!loadedOlderTurns.length) return liveTurns;
    const liveIds = new Set(liveTurns.map((t) => t.id));
    const olderFiltered = loadedOlderTurns.filter((t) => !liveIds.has(t.id));
    return olderFiltered.concat(liveTurns);
  }

  async function loadOlderHistory() {
    if (isLoadingOlder || loadedStartIndex === null || loadedStartIndex <= 0 || !currentSnapshot) return;
    isLoadingOlder = true;
    const epoch = historyEpoch;
    renderTimeline(currentSnapshot);

    const scrollEl = $("timelineScroll");
    const beforeIndex = loadedStartIndex;
    try {
      const resp = await fetch(
        "/api/share/history?s=" + encodeURIComponent(shareId) +
        "&beforeIndex=" + encodeURIComponent(String(beforeIndex)) +
        "&limit=15",
        { credentials: "same-origin", cache: "no-store" }
      );
      if (epoch !== historyEpoch) return;
      if (!resp.ok) return;
      const page = await resp.json().catch(() => null);
      if (epoch !== historyEpoch) return;
      if (!page || !Array.isArray(page.turns)) return;

      const prevScrollHeight = scrollEl.scrollHeight;
      const prevScrollTop = scrollEl.scrollTop;

      const existingIds = new Set(loadedOlderTurns.map((t) => t.id));
      const newPrefix = page.turns.filter((t) => !existingIds.has(t.id));
      loadedOlderTurns = newPrefix.concat(loadedOlderTurns);
      loadedStartIndex = typeof page.startTurnIndex === "number" ? page.startTurnIndex : 0;

      isLoadingOlder = false;
      renderTimeline(currentSnapshot);
      // Anchor viewport so the currently visible message stays pinned in place.
      const heightDelta = scrollEl.scrollHeight - prevScrollHeight;
      scrollEl.scrollTop = Math.max(0, prevScrollTop + heightDelta);
      updateScrollBottomButton();
      return;
    } catch (_) {
    } finally {
      if (isLoadingOlder) {
        isLoadingOlder = false;
        if (currentSnapshot) renderTimeline(currentSnapshot);
      }
    }
  }

  $("timelineScroll").addEventListener("scroll", () => {
    updateScrollBottomButton();
    const scrollEl = $("timelineScroll");
    if (hasCompletedInitialScroll && scrollEl.scrollTop <= 180 && loadedStartIndex !== null && loadedStartIndex > 0 && !isLoadingOlder) {
      loadOlderHistory();
    }
  }, { passive: true });

  $("scrollBottomBtn").addEventListener("click", () => {
    scrollToBottom(true);
  });

  function pruneQuestionStateForSnapshot(snap) {
    const validRequestIds = new Set();
    const turns = Array.isArray(snap.turns) ? snap.turns : [];
    for (const turn of turns) {
      const prompts = Array.isArray(turn.questionPrompts) ? turn.questionPrompts : [];
      for (const prompt of prompts) {
        if (prompt && prompt.requestId) validRequestIds.add(prompt.requestId);
      }
    }
    for (const reqId of Object.keys(questionDrafts)) {
      if (!validRequestIds.has(reqId)) delete questionDrafts[reqId];
    }
    for (const reqId of Object.keys(questionErrors)) {
      if (!validRequestIds.has(reqId)) delete questionErrors[reqId];
    }
  }

  function applySnapshot(snap) {
    const scrollEl = $("timelineScroll");
    const isInitial = !hasCompletedInitialScroll;
    const wasNearBottom = isInitial || (scrollEl.scrollHeight - scrollEl.scrollTop - scrollEl.clientHeight) < 140;
    currentSnapshot = snap;

    const liveTurns = Array.isArray(snap.turns) ? snap.turns : [];
    const liveTurnIds = liveTurns.map((t) => t.id);
    const snapStart = typeof snap.startTurnIndex === "number" ? snap.startTurnIndex : 0;
    const snapTotal = typeof snap.totalTurnsCount === "number"
      ? snap.totalTurnsCount
      : liveTurns.length;
    const turnsShrank = lastTotalTurnsCount !== null && snapTotal < lastTotalTurnsCount;
    const previousStart = lastTotalTurnsCount !== null ? Math.max(0, lastTotalTurnsCount - lastVisibleTurnIds.length) : null;
    const incompatibleTimeline = previousStart !== null
      && lastVisibleTurnIds.length > 0
      && liveTurnIds.length > 0
      && snapStart <= previousStart
      && !liveTurnIds.includes(lastVisibleTurnIds[0]);
    const didResetHistory = needsHistoryResetOnNextSnapshot
      || turnsShrank
      || incompatibleTimeline
      || (snapStart === 0 && loadedOlderTurns.length > 0);
    if (didResetHistory) {
      needsHistoryResetOnNextSnapshot = false;
      historyEpoch += 1;
      loadedOlderTurns = [];
      loadedStartIndex = snapStart;
      pruneQuestionStateForSnapshot(snap);
    } else if (loadedStartIndex === null) {
      loadedStartIndex = snapStart;
    } else if (snapStart < loadedStartIndex) {
      loadedStartIndex = snapStart;
    }
    lastTotalTurnsCount = snapTotal;
    lastVisibleTurnIds = liveTurnIds;

    document.title = (snap.threadTitle || "共享会话") + " · DiffCode";
    $("headerTitle").textContent = snap.threadTitle || "共享会话";
    $("guestPill").textContent = "访客 · " + snap.guestName + (snap.visitorCount > 1 ? " (" + snap.visitorCount + "人)" : "");
    $("policyPill").textContent = snap.riskCheckEnabled ? "AI 风控自动放行" : "人工确认模式";
    $("policyPill").className = snap.riskCheckEnabled ? "pill risk" : "pill";
    $("modelLabel").textContent = snap.modelLabel || "";
    $("composerHint").textContent = snap.riskCheckEnabled
      ? "低风险消息自动发送，有风险时由分享者确认（回答静默不发推送）"
      : "发送的消息需分享者确认后送达助手（回答静默不发推送）";
    updateExpiryPill();

    renderTimeline(snap);
    if (isInitial) {
      hasCompletedInitialScroll = true;
      scrollToBottom(false);
      requestAnimationFrame(() => {
        scrollToBottom(false);
        setTimeout(() => scrollToBottom(false), 60);
      });
    } else if (wasNearBottom || turnsShrank || incompatibleTimeline) {
      requestAnimationFrame(() => scrollToBottom(false));
    } else {
      updateScrollBottomButton();
    }
  }

  function escapeHtml(str) {
    return String(str || "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function renderMarkdown(md) {
    if (!md) return "";
    const codeBlocks = [];
    let text = String(md).replace(/\r\n/g, "\n");
    text = text.replace(/```([a-zA-Z0-9_+-]*)\n([\s\S]*?)```/g, (_, lang, code) => {
      const idx = codeBlocks.length;
      codeBlocks.push({ lang: lang || "text", code });
      return "@@CODEBLOCK_" + idx + "@@";
    });

    const lines = text.split("\n");
    let html = "";
    const listStack = [];

    function closeListsTo(targetDepth) {
      while (listStack.length > targetDepth) {
        const top = listStack.pop();
        if (top.liOpen) html += "</li>";
        html += top.type === "ol" ? "</ol>" : "</ul>";
      }
    }

    function closeLists() {
      closeListsTo(0);
    }

    function measureIndent(s) {
      let n = 0;
      for (let k = 0; k < s.length; k++) {
        if (s[k] === "\t") n += 2;
        else if (s[k] === " ") n += 1;
        else break;
      }
      return n;
    }

    function parseListLine(raw) {
      const ulM = raw.match(/^([ \t]*)[-*+]\s+(.*)$/);
      if (ulM) return { type: "ul", indent: measureIndent(ulM[1]), start: 1, content: ulM[2] };
      const olM = raw.match(/^([ \t]*)(\d+)\.\s+(.*)$/);
      if (olM) return { type: "ol", indent: measureIndent(olM[1]), start: parseInt(olM[2], 10), content: olM[3] };
      return null;
    }

    function openListTag(item) {
      if (item.type === "ol" && item.start !== 1) {
        return '<ol start="' + item.start + '">';
      }
      return "<" + item.type + ">";
    }

    function parseTableRow(raw) {
      const trimmed = String(raw || "").trim();
      if (!trimmed || !trimmed.includes("|")) return null;
      let body = trimmed;
      if (body.startsWith("|")) body = body.slice(1);
      if (body.endsWith("|")) {
        let bs = 0;
        for (let k = body.length - 2; k >= 0 && body[k] === "\\"; k--) bs++;
        if (bs % 2 === 0) body = body.slice(0, -1);
      }

      const cells = [];
      let current = "";
      let inCode = false;
      let sawPipe = trimmed.startsWith("|") || trimmed.endsWith("|");

      for (let k = 0; k < body.length; k++) {
        const ch = body[k];
        if (!inCode && ch === "\\" && k + 1 < body.length && body[k + 1] === "|") {
          current += "|";
          k++;
          continue;
        }
        if (ch === "`") {
          inCode = !inCode;
          current += ch;
          continue;
        }
        if (ch === "|" && !inCode) {
          sawPipe = true;
          cells.push(current.trim());
          current = "";
          continue;
        }
        current += ch;
      }
      if (!sawPipe) return null;
      cells.push(current.trim());
      return cells;
    }

    function parseTableDelimiterRow(raw) {
      const trimmed = String(raw || "").trim();
      if (!trimmed.includes("|") || !trimmed.includes("-")) return null;
      const cells = parseTableRow(trimmed);
      if (!cells || !cells.length) return null;
      const alignments = [];
      for (let k = 0; k < cells.length; k++) {
        const cell = cells[k].trim();
        if (!/^:?-{1,}:?$/.test(cell)) return null;
        const left = cell.startsWith(":");
        const right = cell.endsWith(":");
        if (left && right) alignments.push("center");
        else if (right) alignments.push("right");
        else alignments.push("left");
      }
      return alignments;
    }

    function isTableTerminator(raw) {
      const trimmed = String(raw || "").trim();
      if (!trimmed) return true;
      if (/^@@CODEBLOCK_(\d+)@@$/.test(trimmed)) return true;
      if (/^#{1,4}\s+/.test(trimmed)) return true;
      if (/^>\s?/.test(trimmed)) return true;
      if (parseListLine(raw)) return true;
      return false;
    }

    function renderTableHtml(headers, alignments, rows) {
      let out = '<div class="table-wrap"><table><thead><tr>';
      for (let c = 0; c < headers.length; c++) {
        const align = alignments[c];
        const alignAttr = align && align !== "left" ? ' style="text-align:' + align + '"' : "";
        out += "<th" + alignAttr + ">" + inlineFormat(headers[c]) + "</th>";
      }
      out += "</tr></thead>";
      if (rows.length > 0) {
        out += "<tbody>";
        for (let r = 0; r < rows.length; r++) {
          out += "<tr>";
          for (let c = 0; c < headers.length; c++) {
            const align = alignments[c];
            const alignAttr = align && align !== "left" ? ' style="text-align:' + align + '"' : "";
            out += "<td" + alignAttr + ">" + inlineFormat(rows[r][c] || "") + "</td>";
          }
          out += "</tr>";
        }
        out += "</tbody>";
      }
      out += "</table></div>";
      return out;
    }

    function inlineFormat(s) {
      let out = escapeHtml(s);
      out = out.replace(/`([^`]+)`/g, '<code class="inline">$1</code>');
      out = out.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
      out = out.replace(/\*([^*]+)\*/g, "<em>$1</em>");
      out = out.replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noopener noreferrer">$1</a>');
      return out;
    }

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      const cbMatch = line.trim().match(/^@@CODEBLOCK_(\d+)@@$/);
      if (cbMatch) {
        const indent = measureIndent(line);
        if (!listStack.length || indent < listStack[listStack.length - 1].indent + 2) {
          closeLists();
        }
        const blk = codeBlocks[Number(cbMatch[1])];
        const cid = "cb_" + Math.random().toString(36).slice(2, 9);
        html += '<div class="code-wrap"><div class="code-head"><span>' + escapeHtml(blk.lang) +
          '</span><button class="copy-btn" data-copy="' + cid + '">复制</button></div><pre id="' + cid + '">' +
          escapeHtml(blk.code) + '</pre></div>';
        continue;
      }
      if (/^#{1,4}\s+/.test(line)) {
        closeLists();
        const level = line.match(/^(#+)/)[1].length;
        html += "<h" + level + ">" + inlineFormat(line.replace(/^#+\s+/, "")) + "</h" + level + ">";
        continue;
      }
      if (/^>\s?/.test(line)) {
        closeLists();
        html += "<blockquote>" + inlineFormat(line.replace(/^>\s?/, "")) + "</blockquote>";
        continue;
      }

      if (i + 1 < lines.length) {
        const tableHeaders = parseTableRow(line);
        const tableAlignments = tableHeaders && tableHeaders.length
          ? parseTableDelimiterRow(lines[i + 1])
          : null;
        if (tableHeaders && tableAlignments && tableAlignments.length === tableHeaders.length) {
          const indent = measureIndent(line);
          if (!listStack.length || indent < listStack[listStack.length - 1].indent + 2) {
            closeLists();
          }
          const colCount = tableHeaders.length;
          const rows = [];
          let r = i + 2;
          while (r < lines.length) {
            const rowLine = lines[r];
            if (isTableTerminator(rowLine)) break;
            const rowCells = parseTableRow(rowLine);
            if (!rowCells) break;
            const padded = [];
            for (let c = 0; c < colCount; c++) {
              padded.push(c < rowCells.length ? rowCells[c] : "");
            }
            rows.push(padded);
            r++;
          }
          html += renderTableHtml(tableHeaders, tableAlignments, rows);
          i = r - 1;
          continue;
        }
      }

      const listItem = parseListLine(line);
      if (listItem) {
        closeListsTo(listStack.reduce((acc, item, idx) => (item.indent <= listItem.indent ? idx + 1 : acc), 0));
        const top = listStack.length ? listStack[listStack.length - 1] : null;
        if (!top || listItem.indent > top.indent) {
          listStack.push({ type: listItem.type, indent: listItem.indent, liOpen: true });
          html += openListTag(listItem) + "<li>" + inlineFormat(listItem.content);
        } else if (top.type === listItem.type) {
          if (top.liOpen) html += "</li>";
          html += "<li>" + inlineFormat(listItem.content);
          top.liOpen = true;
        } else {
          closeListsTo(listStack.length - 1);
          listStack.push({ type: listItem.type, indent: listItem.indent, liOpen: true });
          html += openListTag(listItem) + "<li>" + inlineFormat(listItem.content);
        }
        continue;
      }

      if (line.trim() === "") {
        if (listStack.length > 0) {
          let j = i + 1;
          while (j < lines.length && lines[j].trim() === "") j++;
          if (j < lines.length) {
            const nextLine = lines[j];
            const nextList = parseListLine(nextLine);
            if (nextList) {
              const base = listStack[0];
              if (nextList.indent > base.indent || (nextList.indent === base.indent && nextList.type === base.type)) {
                continue;
              }
            } else if (
              !/^#{1,4}\s+/.test(nextLine.trim()) &&
              !/^>\s?/.test(nextLine.trim()) &&
              measureIndent(nextLine) >= listStack[listStack.length - 1].indent + 2
            ) {
              continue;
            }
          }
        }
        closeLists();
        continue;
      }

      if (listStack.length > 0 && measureIndent(line) >= listStack[listStack.length - 1].indent + 2) {
        html += "<p>" + inlineFormat(line.trim()) + "</p>";
        continue;
      }

      closeLists();
      html += "<p>" + inlineFormat(line) + "</p>";
    }
    closeLists();
    return html;
  }

  function renderAttachments(atts) {
    if (!atts || !atts.length) return "";
    return '<div class="att-grid">' + atts.map((a) => {
      if (a.isImage) {
        return '<img class="att-thumb" src="' + escapeHtml(a.url) + '" alt="' + escapeHtml(a.name) + '" data-zoom="' + escapeHtml(a.url) + '" />';
      }
      return '<a class="pill" href="' + escapeHtml(a.url) + '" target="_blank">' + escapeHtml(a.name) + '</a>';
    }).join("") + '</div>';
  }

  function toolChipClass(st) {
    if (!st) return "";
    if (st.includes("error") || st.includes("denied") || st === "failed") return "err";
    if (st.includes("available") || st === "completed") return "ok";
    return "run";
  }

  function getQuestionDraft(reqId, qId) {
    if (!questionDrafts[reqId]) questionDrafts[reqId] = {};
    if (!questionDrafts[reqId][qId]) questionDrafts[reqId][qId] = { selected: [], custom: "" };
    return questionDrafts[reqId][qId];
  }

  function groupTurnItems(items) {
    const grouped = [];
    let currentActivity = null;
    for (const item of (items || [])) {
      const isActivity = (item.kind === "thinking" && item.text) || item.kind === "toolCall";
      if (isActivity) {
        if (!currentActivity) {
          currentActivity = { kind: "activityGroup", steps: [] };
          grouped.push(currentActivity);
        }
        currentActivity.steps.push(item);
      } else {
        currentActivity = null;
        grouped.push(item);
      }
    }
    return grouped;
  }

  function renderSingleActivityStep(item) {
    if (item.kind === "thinking" && item.text) {
      const did = "think_" + item.id;
      const openAttr = openDetailsIds.has(did) ? " open" : "";
      const dur = item.durationSeconds ? (" · " + item.durationSeconds.toFixed(1) + "s") : "";
      return '<details class="block" data-did="' + did + '"' + openAttr + '><summary><span class="summary-left"><span>💭</span><span class="summary-title">思考过程' + dur + '</span></span>' +
        (item.isStreaming ? '<span class="status-chip run">进行中</span>' : '') +
        '</summary><div class="block-body">' + escapeHtml(item.text) + '</div></details>';
    }
    if (item.kind === "toolCall") {
      const did = "tool_" + item.id;
      const openAttr = openDetailsIds.has(did) ? " open" : "";
      const chipCls = toolChipClass(item.toolStatus);
      const dur = item.durationMs ? (" · " + (item.durationMs / 1000).toFixed(1) + "s") : "";
      let out = '<details class="block" data-did="' + did + '"' + openAttr + '><summary><span class="summary-left"><span>🛠</span><span class="summary-title">' +
        escapeHtml(item.toolTitle || "工具调用") + dur + '</span></span>' +
        '<span class="status-chip ' + chipCls + '">' + escapeHtml(item.toolStatus || "running") + '</span></summary>' +
        '<div class="block-body mono">';
      if (item.toolInput) {
        out += '<div class="tool-label">输入</div>' + escapeHtml(item.toolInput);
      }
      if (item.toolOutput) {
        out += '<div class="tool-label">输出</div>' + escapeHtml(item.toolOutput);
      }
      if (!item.toolInput && !item.toolOutput) {
        out += '(无输出详情)';
      }
      out += '</div></details>';
      return out;
    }
    return "";
  }

  function renderActivityGroup(turnId, groupIdx, steps, turnStatus) {
    if (!steps.length) return "";
    if (steps.length === 1 && steps[0].kind === "thinking") {
      return renderSingleActivityStep(steps[0]);
    }
    const gid = "actgrp_" + turnId + "_" + groupIdx;
    const openAttr = openDetailsIds.has(gid) ? " open" : "";

    let thinkCount = 0;
    let toolCount = 0;
    let errCount = 0;
    let runningCount = 0;
    let totalSec = 0;
    let activeStepTitle = "";

    for (const s of steps) {
      if (s.kind === "thinking") {
        thinkCount += 1;
        if (s.durationSeconds) totalSec += s.durationSeconds;
        if (s.isStreaming) {
          runningCount += 1;
          activeStepTitle = "思考中…";
        }
      } else if (s.kind === "toolCall") {
        toolCount += 1;
        if (s.durationMs) totalSec += s.durationMs / 1000;
        const st = s.toolStatus || "";
        const cls = toolChipClass(st);
        if (cls === "err") errCount += 1;
        else if (cls === "run") {
          runningCount += 1;
          activeStepTitle = s.toolTitle || "执行工具";
        }
      }
    }

    const parts = [];
    if (thinkCount > 0) parts.push(thinkCount + " 次思考");
    if (toolCount > 0) parts.push(toolCount + " 次工具调用");
    const durSuffix = totalSec >= 0.1 ? (" · " + totalSec.toFixed(1) + "s") : "";
    const isLive = turnStatus === "running" && runningCount > 0;
    const summaryText = isLive
      ? ("正在执行：" + activeStepTitle + "（" + parts.join("、") + "）")
      : ("执行过程 · " + parts.join("、") + durSuffix);

    let chipHtml = "";
    if (isLive) {
      chipHtml = '<span class="status-chip run">进行中</span>';
    } else if (errCount > 0) {
      chipHtml = '<span class="status-chip err">含 ' + errCount + ' 项异常</span>';
    } else {
      chipHtml = '<span class="status-chip ok">' + steps.length + ' 步</span>';
    }

    const innerHtml = steps.map(renderSingleActivityStep).join("");
    return '<details class="activity-group" data-did="' + gid + '"' + openAttr + '>' +
      '<summary><span class="summary-left"><span class="activity-caret">▶</span><span class="summary-title">' +
      escapeHtml(summaryText) + '</span></span>' + chipHtml + '</summary>' +
      '<div class="activity-group-body">' + innerHtml + '</div></details>';
  }

  function renderTimeline(snap) {
    const root = $("timeline");
    const mergedTurns = getMergedTurns(snap);
    if (!mergedTurns.length && !snap.guestMessages.length) {
      root.innerHTML = '<div class="empty-state">会话暂无消息，在下方输入内容开始交流吧。</div>';
      return;
    }

    // Preserve focus & caret if guest is actively typing in a question custom input.
    let focusRestore = null;
    const activeEl = document.activeElement;
    if (activeEl && activeEl.classList && activeEl.classList.contains("qform-custom-input")) {
      focusRestore = {
        reqId: activeEl.getAttribute("data-q-req"),
        qId: activeEl.getAttribute("data-q-id"),
        start: activeEl.selectionStart,
        end: activeEl.selectionEnd
      };
    }

    const questionResponsesByReq = {};
    const renderedQuestionReqIds = new Set();
    for (const gm of (snap.guestMessages || [])) {
      if (gm.kind === "questionResponse" && gm.requestId) {
        if (!questionResponsesByReq[gm.requestId]) questionResponsesByReq[gm.requestId] = [];
        questionResponsesByReq[gm.requestId].push(gm);
      }
    }

    let html = "";
    const remainingOlder = loadedStartIndex !== null ? Math.max(0, loadedStartIndex) : 0;
    if (remainingOlder > 0) {
      html += '<div class="history-banner"><button type="button" class="history-btn" id="loadOlderBtn"' +
        (isLoadingOlder ? ' disabled' : '') + '>' +
        (isLoadingOlder ? '⏳ 正在加载更早历史…' : ('↑ 还有 ' + remainingOlder + ' 轮更早历史（向上滚动或点击加载）')) +
        '</button></div>';
    }

    for (const turn of mergedTurns) {
      html += '<section class="turn">';
      // User bubble
      const isGuest = Boolean(turn.guestSenderName);
      html += '<div class="msg-row user"><div class="user-bubble' + (isGuest ? ' guest' : '') + '">';
      if (isGuest) {
        html += '<div class="sender-tag">访客 · ' + escapeHtml(turn.guestSenderName) + '</div>';
      }
      html += '<div>' + escapeHtml(turn.userMessage) + '</div>';
      html += renderAttachments(turn.attachments);
      html += '</div></div>';

      // Assistant card
      const hasBody = (turn.items && turn.items.length > 0) || Boolean(turn.assistantMarkdown) || turn.status === "running" || turn.status === "failed";
      if (hasBody) {
        html += '<div class="msg-row assistant"><div class="assistant-box">';
        html += '<div class="assistant-meta"><span>助手回复</span>';
        if (turn.status === "running") {
          html += '<span class="running-badge"><span class="pulse"></span>思考 / 执行中…</span>';
        } else if (turn.status === "waitingApproval") {
          html += '<span style="color:var(--warn);font-weight:600;">等待主人审批</span>';
        } else if (turn.status === "failed") {
          html += '<span style="color:var(--danger);font-weight:600;">执行失败</span>';
        } else if (turn.status === "cancelled") {
          html += '<span>已中断</span>';
        } else {
          html += '<span>已完成</span>';
        }
        html += '</div>';

        let renderedMarkdownInItems = false;
        const groupedItems = groupTurnItems(turn.items || []);
        let actGroupCounter = 0;
        for (const item of groupedItems) {
          if (item.kind === "activityGroup") {
            html += renderActivityGroup(turn.id, actGroupCounter++, item.steps, turn.status);
          } else if (item.kind === "markdown" && item.text) {
            renderedMarkdownInItems = true;
            html += '<div class="md">' + renderMarkdown(item.text) + '</div>';
          } else if (item.kind === "userSteerMessage") {
            html += '<div class="msg-row user" style="width:100%"><div class="user-bubble">' + escapeHtml(item.text || "") + renderAttachments(item.attachments) + '</div></div>';
          } else if (item.kind === "questionForm") {
            const reqId = item.requestId || item.id;
            renderedQuestionReqIds.add(reqId);
            const decision = item.requestDecision || "";
            const isPending = !decision;
            const isCancelled = decision === "cancel" || decision === "denyOnce" || decision === "denyAlways";
            const statusText = isPending
              ? "等待作答"
              : (isCancelled ? "已取消" : (item.resolvedByLabel || "已回答"));
            const statusCls = isPending ? "run" : (isCancelled ? "err" : "ok");
            const titleText = item.requestTitle || "助手提问单";
            const qs = item.questions || [];
            const hasRequiredSecret = qs.some((q) => q.isSecret && q.isRequired);
            const canGuestAnswer = isPending && !hasRequiredSecret;
            const relatedPending = questionResponsesByReq[reqId] || [];
            const hasActiveMine = relatedPending.some((m) => m.isMine && (m.status === "checking" || m.status === "pendingApproval"));

            html += '<div class="qform-card' + (isPending ? ' pending' : '') + '" data-qform-req="' + escapeHtml(reqId) + '">';
            html += '<div class="qform-head"><span class="qform-head-title"><span>📋</span><span>' + escapeHtml(titleText) + '</span></span>' +
              '<span class="status-chip ' + statusCls + '">' + escapeHtml(statusText) + '</span></div>';
            if (item.requestDetail) {
              html += '<div class="qform-detail">' + escapeHtml(item.requestDetail) + '</div>';
            }
            html += '<div class="qform-list">';
            qs.forEach((q, qIdx) => {
              const draft = canGuestAnswer ? getQuestionDraft(reqId, q.id) : null;
              const answers = Array.isArray(q.selectedAnswers) ? q.selectedAnswers : [];
              const answerSet = new Set(answers.map((a) => String(a).trim()));
              const draftSelectedSet = new Set((draft ? draft.selected : []).map((a) => String(a).trim()));
              const matchedLabels = new Set();
              const modeTag = (q.options && q.options.length)
                ? (q.isMultiSelect ? "多选" : "单选")
                : "文本回答";
              html += '<div class="qform-item"><div class="qform-q-head">';
              html += '<span class="qform-q-idx">Q' + (qIdx + 1) + '</span>';
              if (q.header) html += '<span class="qform-q-tag">' + escapeHtml(q.header) + '</span>';
              html += '<span class="qform-q-tag">' + modeTag + '</span>';
              if (q.isRequired && isPending) html += '<span class="qform-q-tag" style="color:var(--warn);">必答</span>';
              html += '</div><div class="qform-q-text">' + escapeHtml(q.question) + '</div>';

              if (q.isSecret && isPending) {
                html += '<div class="status-note">此题涉及敏感信息，仅限分享者在桌面端填写。</div>';
              } else {
                if (q.options && q.options.length) {
                  html += '<div class="qform-opts">';
                  for (const opt of q.options) {
                    const isSel = canGuestAnswer
                      ? draftSelectedSet.has(String(opt.id).trim())
                      : (answerSet.has(String(opt.id).trim()) || answerSet.has(String(opt.label).trim()));
                    if (isSel) {
                      matchedLabels.add(String(opt.id).trim());
                      matchedLabels.add(String(opt.label).trim());
                    }
                    const mark = q.isMultiSelect ? (isSel ? "☑" : "☐") : (isSel ? "●" : "○");
                    if (canGuestAnswer) {
                      html += '<button type="button" class="qform-opt interactive' + (isSel ? ' selected' : '') + '"' +
                        ' data-q-opt-req="' + escapeHtml(reqId) + '"' +
                        ' data-q-opt-qid="' + escapeHtml(q.id) + '"' +
                        ' data-q-opt-val="' + escapeHtml(opt.id) + '"' +
                        ' data-q-opt-multi="' + (q.isMultiSelect ? '1' : '0') + '">' +
                        '<span class="qform-opt-mark">' + mark + '</span><div><div>' + escapeHtml(opt.label) + '</div>' +
                        (opt.description ? '<div class="qform-opt-desc">' + escapeHtml(opt.description) + '</div>' : '') +
                        '</div></button>';
                    } else {
                      html += '<div class="qform-opt' + (isSel ? ' selected' : '') + '"><span class="qform-opt-mark">' + mark + '</span><div><div>' + escapeHtml(opt.label) + '</div>';
                      if (opt.description) html += '<div class="qform-opt-desc">' + escapeHtml(opt.description) + '</div>';
                      html += '</div></div>';
                    }
                  }
                  html += '</div>';
                }

                if (canGuestAnswer && (q.allowCustomAnswer || !(q.options && q.options.length))) {
                  const placeholder = (q.options && q.options.length) ? "或者输入其他自定义回答…" : "输入你的回答…";
                  html += '<input type="text" class="qform-custom-input" maxlength="1000"' +
                    ' data-q-req="' + escapeHtml(reqId) + '"' +
                    ' data-q-id="' + escapeHtml(q.id) + '"' +
                    ' data-q-multi="' + (q.isMultiSelect ? '1' : '0') + '"' +
                    ' placeholder="' + placeholder + '"' +
                    ' value="' + escapeHtml(draft ? draft.custom : "") + '" />';
                }

                if (!isPending) {
                  const extraAnswers = answers.filter((a) => !matchedLabels.has(String(a).trim()));
                  if (extraAnswers.length) {
                    html += '<div class="qform-custom-ans">已填回答：' + escapeHtml(extraAnswers.join("、")) + '</div>';
                  }
                }
              }
              html += '</div>';
            });
            html += '</div>';

            if (questionErrors[reqId]) {
              html += '<div class="qform-inline-err">' + escapeHtml(questionErrors[reqId]) + '</div>';
            }

            if (canGuestAnswer) {
              const busy = Boolean(questionSubmitting[reqId]);
              const policyTip = snap.riskCheckEnabled
                ? "提交后由 AI 风险验证：无风险自动提交，有风险将提示分享者确认"
                : "提交后将等待分享者确认后送达助手";
              html += '<div class="qform-actions"><span style="font-size:11px;color:var(--text-3);">' + policyTip + '</span>' +
                '<button type="button" class="qform-submit-btn" data-q-submit="' + escapeHtml(reqId) + '"' +
                (busy ? ' disabled' : '') + '>' + (busy ? '提交中…' : (hasActiveMine ? '重新提交回答' : '提交回答')) + '</button></div>';
            } else if (isPending && hasRequiredSecret) {
              html += '<div class="qform-foot">此提问单包含必填敏感信息题，仅限分享者在桌面端填写。</div>';
            }

            if (isPending && relatedPending.length) {
              html += '<div class="qform-pending-list">';
              for (const pm of relatedPending) {
                const isDis = pm.status === "dismissed";
                const bHtml = pm.status === "checking"
                  ? '<span class="badge checking">AI 风险审核中…</span>'
                  : (pm.status === "pendingApproval"
                    ? '<span class="badge pending">等待分享者确认提交</span>'
                    : '<span class="badge dismissed">未采用（已拒绝）</span>');
                html += '<div class="qform-pending-row' + (isDis ? ' dismissed' : '') + '">' +
                  '<div class="pending-meta"><strong>' + escapeHtml(pm.guestName) + (pm.isMine ? '（我）' : '') + '</strong>' + bHtml +
                  (isDis && pm.isMine ? '<button type="button" class="pending-del-btn" data-del-msg="' + escapeHtml(pm.id) + '" title="删除这条未采用回答">删除</button>' : '') +
                  '</div>' +
                  '<div style="white-space:pre-wrap;word-break:break-word;">' + escapeHtml(pm.text) + '</div>' +
                  (pm.status === "pendingApproval" && pm.riskReason ? '<div class="risk-note">提示：' + escapeHtml(pm.riskReason) + '</div>' : '') +
                  '</div>';
              }
              html += '</div>';
            }

            html += '</div>';
          } else if (item.kind === "statusNote" && item.text) {
            html += '<div class="status-note' + (item.isError ? ' err' : '') + '">' + escapeHtml(item.text) + '</div>';
          } else if (item.kind === "error" && item.text) {
            html += '<div class="status-note err">' + escapeHtml(item.text) + '</div>';
          }
        }

        if (!renderedMarkdownInItems && turn.assistantMarkdown) {
          html += '<div class="md">' + renderMarkdown(turn.assistantMarkdown) + '</div>';
        }
        if (turn.errorMessage) {
          html += '<div class="status-note err">' + escapeHtml(turn.errorMessage) + '</div>';
        }

        if (turn.changedFiles && turn.changedFiles.length) {
          html += '<div class="files-strip">';
          for (const f of turn.changedFiles) {
            html += '<span class="file-chip" title="共享视图仅展示文件变更统计，代码 diff 已隐藏">' +
              escapeHtml(f.path) +
              ' <span class="stat-add">+' + f.additions + '</span>' +
              ' <span class="stat-del">-' + f.deletions + '</span></span>';
          }
          html += '</div>';
        }

        html += '</div></div>';
      }
      html += '</section>';
    }

    // Pending / Checking / Dismissed guest messages (excluding question responses already shown inline on their card)
    const standaloneGuestMsgs = (snap.guestMessages || []).filter((gm) => {
      if (gm.kind === "questionResponse" && gm.requestId && renderedQuestionReqIds.has(gm.requestId)) {
        return false;
      }
      return true;
    });
    if (standaloneGuestMsgs.length) {
      html += '<div class="guest-queue">';
      for (const gm of standaloneGuestMsgs) {
        const isDismissed = gm.status === "dismissed";
        let badgeHtml = "";
        if (gm.status === "checking") {
          badgeHtml = '<span class="badge checking">AI 风险审核中…</span>';
        } else if (gm.status === "pendingApproval") {
          badgeHtml = '<span class="badge pending">等待分享者确认发送</span>';
        } else if (isDismissed) {
          badgeHtml = '<span class="badge dismissed">未发送（已拒绝）</span>';
        }
        html += '<div class="guest-pending-bubble' + (isDismissed ? ' dismissed' : '') + '">';
        html += '<div class="pending-meta"><strong>' + escapeHtml(gm.guestName) + (gm.isMine ? '（我）' : '') + '</strong>' + badgeHtml +
          (isDismissed && gm.isMine ? '<button type="button" class="pending-del-btn" data-del-msg="' + escapeHtml(gm.id) + '" title="删除这条未发送消息">删除</button>' : '') +
          '</div>';
        if (gm.text) html += '<div style="white-space:pre-wrap;word-break:break-word;">' + escapeHtml(gm.text) + '</div>';
        html += renderAttachments(gm.attachments);
        if (gm.status === "pendingApproval" && gm.riskReason) {
          html += '<div class="risk-note">提示：' + escapeHtml(gm.riskReason) + '</div>';
        }
        html += '</div>';
      }
      html += '</div>';
    }

    root.innerHTML = html;

    // Preserve details open/close state across SSE updates
    const loadOlderBtn = $("loadOlderBtn");
    if (loadOlderBtn) {
      loadOlderBtn.addEventListener("click", () => loadOlderHistory());
    }

    root.querySelectorAll("details[data-did]").forEach((el) => {
      el.addEventListener("toggle", () => {
        const id = el.getAttribute("data-did");
        if (el.open) openDetailsIds.add(id);
        else openDetailsIds.delete(id);
      });
    });

    root.querySelectorAll("[data-copy]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        const pre = document.getElementById(btn.getAttribute("data-copy"));
        if (!pre) return;
        try {
          await navigator.clipboard.writeText(pre.textContent || "");
          btn.textContent = "已复制";
          setTimeout(() => { btn.textContent = "复制"; }, 1200);
        } catch (_) {}
      });
    });

    root.querySelectorAll("[data-zoom]").forEach((img) => {
      img.addEventListener("click", () => openLightbox(img.getAttribute("data-zoom")));
    });

    // Interactive question form event bindings
    root.querySelectorAll("[data-q-opt-req]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const reqId = btn.getAttribute("data-q-opt-req");
        const qId = btn.getAttribute("data-q-opt-qid");
        const val = btn.getAttribute("data-q-opt-val");
        const isMulti = btn.getAttribute("data-q-opt-multi") === "1";
        const draft = getQuestionDraft(reqId, qId);
        if (isMulti) {
          const idx = draft.selected.indexOf(val);
          if (idx >= 0) draft.selected.splice(idx, 1);
          else draft.selected.push(val);
        } else {
          draft.selected = [val];
          draft.custom = "";
        }
        delete questionErrors[reqId];
        if (currentSnapshot) renderTimeline(currentSnapshot);
      });
    });

    root.querySelectorAll(".qform-custom-input").forEach((input) => {
      input.addEventListener("input", () => {
        const reqId = input.getAttribute("data-q-req");
        const qId = input.getAttribute("data-q-id");
        const isMulti = input.getAttribute("data-q-multi") === "1";
        const draft = getQuestionDraft(reqId, qId);
        draft.custom = input.value;
        if (!isMulti && input.value.trim()) {
          if (draft.selected.length) {
            draft.selected = [];
            // Clear visual selection on sibling single-select buttons without full re-render
            const card = input.closest(".qform-item");
            if (card) {
              card.querySelectorAll(".qform-opt.selected").forEach((b) => {
                b.classList.remove("selected");
                const m = b.querySelector(".qform-opt-mark");
                if (m) m.textContent = "○";
              });
            }
          }
        }
      });
    });

    root.querySelectorAll("[data-q-submit]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const reqId = btn.getAttribute("data-q-submit");
        submitQuestionForm(reqId);
      });
    });

    root.querySelectorAll("[data-del-msg]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const msgId = btn.getAttribute("data-del-msg");
        deleteDismissedMessage(msgId, btn);
      });
    });

    if (focusRestore) {
      const target = root.querySelector(
        '.qform-custom-input[data-q-req="' + CSS.escape(focusRestore.reqId) + '"][data-q-id="' + CSS.escape(focusRestore.qId) + '"]'
      );
      if (target) {
        target.focus();
        try {
          if (typeof focusRestore.start === "number" && typeof focusRestore.end === "number") {
            target.setSelectionRange(focusRestore.start, focusRestore.end);
          }
        } catch (_) {}
      }
    }
  }

  async function deleteDismissedMessage(msgId, btn) {
    if (!msgId || !currentSnapshot) return;
    const errBox = $("composerError");
    if (errBox) errBox.classList.add("hidden");
    if (btn) {
      btn.disabled = true;
      btn.textContent = "删除中…";
    }
    try {
      const resp = await fetch("/api/share/messages/delete?s=" + encodeURIComponent(shareId), {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ messageId: msgId })
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        if (errBox) {
          errBox.textContent = data.error || "删除失败，请重试。";
          errBox.classList.remove("hidden");
        }
        if (btn) {
          btn.disabled = false;
          btn.textContent = "删除";
        }
        return;
      }
      if (currentSnapshot && Array.isArray(currentSnapshot.guestMessages)) {
        currentSnapshot.guestMessages = currentSnapshot.guestMessages.filter((m) => m.id !== msgId);
        renderTimeline(currentSnapshot);
      }
    } catch (_) {
      if (errBox) {
        errBox.textContent = "网络异常，删除失败。";
        errBox.classList.remove("hidden");
      }
      if (btn) {
        btn.disabled = false;
        btn.textContent = "删除";
      }
    }
  }

  async function submitQuestionForm(reqId) {
    if (!currentSnapshot || questionSubmitting[reqId]) return;
    let formItem = null;
    for (const t of getMergedTurns(currentSnapshot)) {
      for (const it of (t.items || [])) {
        if (it.kind === "questionForm" && (it.requestId || it.id) === reqId) {
          formItem = it;
          break;
        }
      }
      if (formItem) break;
    }
    if (!formItem) return;

    const answers = {};
    for (const q of (formItem.questions || [])) {
      if (q.isSecret) continue;
      const draft = getQuestionDraft(reqId, q.id);
      const vals = [];
      for (const s of (draft.selected || [])) {
        if (String(s).trim()) vals.push(String(s).trim());
      }
      const customTrimmed = String(draft.custom || "").trim();
      if (customTrimmed) {
        if (!q.isMultiSelect) {
          vals.length = 0;
        }
        if (!vals.includes(customTrimmed)) vals.push(customTrimmed);
      }
      if (!vals.length && q.isRequired) {
        questionErrors[reqId] = "请先完成必答题：" + (q.header || q.question);
        renderTimeline(currentSnapshot);
        return;
      }
      if (vals.length) {
        answers[q.id] = vals;
      }
    }

    if (!Object.keys(answers).length) {
      questionErrors[reqId] = "请至少选择或填写一项回答后再提交。";
      renderTimeline(currentSnapshot);
      return;
    }

    delete questionErrors[reqId];
    questionSubmitting[reqId] = true;
    renderTimeline(currentSnapshot);

    try {
      const resp = await fetch("/api/share/question-answers?s=" + encodeURIComponent(shareId), {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ requestId: reqId, answers })
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        questionErrors[reqId] = data.error || "提交失败，请重试。";
      } else {
        delete questionDrafts[reqId];
      }
    } catch (_) {
      questionErrors[reqId] = "网络异常，提交失败。";
    } finally {
      questionSubmitting[reqId] = false;
      if (currentSnapshot) renderTimeline(currentSnapshot);
    }
  }

  // Image attachments handling
  function renderPreviews() {
    const strip = $("previewStrip");
    if (!pendingImages.length) {
      strip.classList.add("hidden");
      strip.innerHTML = "";
      return;
    }
    strip.classList.remove("hidden");
    strip.innerHTML = pendingImages.map((img, i) =>
      '<div class="preview-item"><img src="' + img.previewUrl + '" alt="" />' +
      '<button class="preview-remove" data-rm="' + i + '" type="button">×</button></div>'
    ).join("");
    strip.querySelectorAll("[data-rm]").forEach((btn) => {
      btn.addEventListener("click", () => {
        pendingImages.splice(Number(btn.getAttribute("data-rm")), 1);
        renderPreviews();
      });
    });
  }

  function addImageFiles(fileList) {
    $("composerError").classList.add("hidden");
    const files = Array.from(fileList || []).filter((f) => f.type.startsWith("image/"));
    for (const f of files) {
      if (pendingImages.length >= 4) {
        showComposerError("单条消息最多附带 4 张图片。");
        break;
      }
      if (f.size > 8 * 1024 * 1024) {
        showComposerError("单张图片请小于 8 MB。");
        continue;
      }
      const reader = new FileReader();
      reader.onload = () => {
        const dataUrl = String(reader.result || "");
        pendingImages.push({
          name: f.name || "image.png",
          mimeType: f.type || "image/png",
          dataBase64: dataUrl,
          previewUrl: dataUrl
        });
        renderPreviews();
      };
      reader.readAsDataURL(f);
    }
  }

  function showComposerError(msg) {
    $("composerError").textContent = msg;
    $("composerError").classList.remove("hidden");
  }

  $("attachBtn").addEventListener("click", () => $("fileInput").click());
  $("fileInput").addEventListener("change", (e) => {
    addImageFiles(e.target.files);
    e.target.value = "";
  });

  $("msgInput").addEventListener("paste", (e) => {
    const items = e.clipboardData && e.clipboardData.items;
    if (!items) return;
    const files = [];
    for (const item of items) {
      if (item.type && item.type.startsWith("image/")) {
        const f = item.getAsFile();
        if (f) files.push(f);
      }
    }
    if (files.length) addImageFiles(files);
  });

  const cbox = $("composerBox");
  cbox.addEventListener("dragover", (e) => { e.preventDefault(); cbox.classList.add("dragover"); });
  cbox.addEventListener("dragleave", () => cbox.classList.remove("dragover"));
  cbox.addEventListener("drop", (e) => {
    e.preventDefault();
    cbox.classList.remove("dragover");
    if (e.dataTransfer && e.dataTransfer.files) addImageFiles(e.dataTransfer.files);
  });

  $("msgInput").addEventListener("input", function () {
    this.style.height = "auto";
    this.style.height = Math.min(this.scrollHeight, 160) + "px";
  });

  $("msgInput").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
      e.preventDefault();
      sendMessage();
    }
  });
  $("sendBtn").addEventListener("click", sendMessage);

  async function sendMessage() {
    if (isSending) return;
    const text = $("msgInput").value.trim();
    if (!text && !pendingImages.length) return;
    isSending = true;
    $("sendBtn").disabled = true;
    $("composerError").classList.add("hidden");

    const payload = {
      text,
      attachments: pendingImages.map((img) => ({
        name: img.name,
        mimeType: img.mimeType,
        dataBase64: img.dataBase64
      }))
    };

    try {
      const resp = await fetch("/api/share/messages?s=" + encodeURIComponent(shareId), {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload)
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        showComposerError(data.error || "发送失败，请重试。");
        return;
      }
      $("msgInput").value = "";
      $("msgInput").style.height = "auto";
      pendingImages = [];
      renderPreviews();
    } catch (_) {
      showComposerError("网络异常，发送失败。");
    } finally {
      isSending = false;
      $("sendBtn").disabled = false;
    }
  }

  init();
})();
</script>
</body>
</html>
"""#
}
