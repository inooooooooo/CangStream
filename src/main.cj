/*
 * =====================================================================
 *  数字人博物馆讲解员 — 基于 CangStream 1.2
 *  Description:  集成知识库检索 + LLM 对话 + SSE 流式讲解的数字人服务
 * =====================================================================
 *
 *  架构：
 *    1. FileStore  — 加载博物馆展品知识库 (data/museum_knowledge.json)
 *    2. JsonServer — 提供 REST + SSE API 路由
 *    3. JsonClient — 调用 LLM (DeepSeek) 生成讲解内容
 *    4. SseSender  — 流式推送讲解文本到前端
 *
 *  API 列表：
 *    GET  /                         — 服务信息
 *    GET  /api/zones                — 展区列表
 *    GET  /api/exhibits             — 全部展品列表
 *    POST /api/exhibits/search      — 按关键词搜索展品
 *    POST /api/chat                 — 与数字人对话（LLM 流式回复）
 *    GET  /api/guide/intro          — 数字人开场白（SSE 流式）
 *    POST /api/guide/zone           — 展区讲解（SSE 流式）
 *    POST /api/guide/exhibit        — 展品讲解（SSE 流式）
 *
 *  启动：cjpm run
 *  前端：浏览器打开 http://127.0.0.1:8080/page
 */
package cangstream

import std.collection.*
import std.io.*
import stdx.encoding.json.*
import cangstream.json.*
import cangstream.http.*
import cangstream.api.*
import cangstream.store.*

// ============================================================
//  全局状态
// ============================================================

// 知识库
let knowledgeStore = FileStore("data/museum_knowledge.json")

// LLM 配置（在 main() 中初始化）
var llmApiKey = ""
var llmBaseUrl = "https://api.deepseek.com"
var llmModel = "deepseek-chat"

// 系统提示词
let SYSTEM_PROMPT = ##"你是中华文明博物馆的数字人讲解员"小文"。你的职责是：
1. 以热情、专业、生动的语气为参观者讲解展品和展区
2. 回答参观者关于展品、历史、文化的各种问题
3. 适时加入有趣的历史故事和冷知识
4. 用通俗易懂的语言解释专业知识
5. 引导参观者探索更多展品

回答要求：
- 语气亲切自然，像在面对面交流
- 适当使用比喻和故事让内容更生动
- 每次回答控制在200字以内，简洁有力
- 如果涉及知识库中的展品，优先使用知识库信息"##

// ============================================================
//  知识库检索辅助函数
// ============================================================

/**
 * 根据展区ID获取展区信息。
 */
func findZone(zoneId: String): ?JsonValue {
    let zones = knowledgeStore.get().pathArray("zones")
    match (zones) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                let zone = arr.get(i)
                match (zone) {
                    case Some(z) =>
                        let id = z.pathString("id") ?? ""
                        if (id == zoneId) {
                            return Some(z)
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return None
}

/**
 * 根据展品ID获取展品信息。
 */
func findExhibit(exhibitId: String): ?JsonValue {
    let exhibits = knowledgeStore.get().pathArray("exhibits")
    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                let exhibit = arr.get(i)
                match (exhibit) {
                    case Some(e) =>
                        let id = e.pathString("id") ?? ""
                        if (id == exhibitId) {
                            return Some(e)
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return None
}

/**
 * 按关键词搜索展品，返回匹配的展品数组。
 */
func searchExhibits(keyword: String): JsonArray {
    let exhibits = knowledgeStore.get().pathArray("exhibits")
    let result = JsonArray()

    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                let exhibit = arr.get(i)
                match (exhibit) {
                    case Some(e) =>
                        let name = e.pathString("name") ?? ""
                        let desc = e.pathString("description") ?? ""
                        let era = e.pathString("era") ?? ""
                        let zoneId = e.pathString("zone_id") ?? ""
                        // 在名称、描述、时代、展区中搜索
                        if (name.contains(keyword) || desc.contains(keyword) ||
                            era.contains(keyword) || zoneId.contains(keyword)) {
                            result.add(e)
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return result
}

/**
 * 获取某展区下所有展品。
 */
func getExhibitsByZone(zoneId: String): JsonArray {
    let exhibits = knowledgeStore.get().pathArray("exhibits")
    let result = JsonArray()

    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                let exhibit = arr.get(i)
                match (exhibit) {
                    case Some(e) =>
                        let zid = e.pathString("zone_id") ?? ""
                        if (zid == zoneId) {
                            result.add(e)
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return result
}

/**
 * 构建展品知识上下文文本。
 */
func buildExhibitContext(exhibit: JsonValue): String {
    let name = exhibit.pathString("name") ?? ""
    let era = exhibit.pathString("era") ?? ""
    let desc = exhibit.pathString("description") ?? ""
    let sig = exhibit.pathString("significance") ?? ""
    let fun = exhibit.pathString("fun_fact") ?? ""
    return "【${name}】\n年代：${era}\n描述：${desc}\n意义：${sig}\n趣味知识：${fun}"
}

/**
 * 构建展区知识上下文文本。
 */
func buildZoneContext(zone: JsonValue): String {
    let name = zone.pathString("name") ?? ""
    let desc = zone.pathString("description") ?? ""
    let intro = zone.pathString("guide_intro") ?? ""
    let highlights = zone.pathArray("highlights")
    var hlText = ""
    match (highlights) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                match (arr.get(i)) {
                    case Some(v) =>
                        // highlights 数组元素是 JsonString
                        match (v.kind()) {
                            case JsonKind.JsString =>
                                hlText = hlText + v.asString().getValue() + "、"
                            case _ => ()
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return "【${name}】\n简介：${desc}\n讲解导语：${intro}\n重点展品：${hlText}"
}

// ============================================================
//  LLM 调用辅助
// ============================================================

/**
 * 调用 LLM 进行非流式对话，返回完整回复文本。
 * 如果未配置 API Key，返回基于知识库的本地回复。
 */
func callLlm(userMessage: String, context: String): String {
    if (llmApiKey.size == 0) {
        return localFallbackReply(userMessage, context)
    }

    let headers = HashMap<String, String>()
    headers.add("Authorization", "Bearer ${llmApiKey}")

    let client = JsonClient(llmBaseUrl, headers, timeoutSeconds: 60)

    // 构建消息
    let messages = Json.arr()
        .add(Json.obj().put("role", "system").put("content", SYSTEM_PROMPT).build())

    if (context.size > 0) {
        messages.add(Json.obj()
            .put("role", "system")
            .put("content", "以下是相关知识库信息，请据此回答：\n${context}")
            .build())
    }

    messages.add(Json.obj().put("role", "user").put("content", userMessage).build())

    let req = Json.obj()
        .put("model", llmModel)
        .put("temperature", 0.8)
        .put("max_tokens", 500)
        .put("messages", messages.build())
        .build()

    let resp = client.post("/v1/chat/completions", req)
    client.close()

    if (resp.isSuccess()) {
        return resp.body.pathString("choices.0.message.content") ?? "抱歉，我暂时无法回答这个问题。"
    }
    return "网络连接出现问题，请稍后再试。"
}

/**
 * 调用 LLM 进行流式对话，通过 SSE 推送到前端。
 */
func callLlmStream(userMessage: String, context: String, sse: SseSender): Unit {
    if (llmApiKey.size == 0) {
        // 本地模式：分段推送模拟流式效果
        let reply = localFallbackReply(userMessage, context)
        streamLocalReply(reply, sse)
        return
    }

    let headers = HashMap<String, String>()
    headers.add("Authorization", "Bearer ${llmApiKey}")

    let client = JsonClient(llmBaseUrl, headers, timeoutSeconds: 60)

    let messages = Json.arr()
        .add(Json.obj().put("role", "system").put("content", SYSTEM_PROMPT).build())

    if (context.size > 0) {
        messages.add(Json.obj()
            .put("role", "system")
            .put("content", "以下是相关知识库信息，请据此回答：\n${context}")
            .build())
    }

    messages.add(Json.obj().put("role", "user").put("content", userMessage).build())

    let req = Json.obj()
        .put("model", llmModel)
        .put("temperature", 0.8)
        .put("max_tokens", 500)
        .put("stream", true)
        .put("messages", messages.build())
        .build()

    client.postStream("/v1/chat/completions", req, { ev: SseEvent =>
        if (ev.isDone()) {
            sse.sendJson(Json.obj().put("type", "done").build())
            return false
        }
        match (ev.parseJson()) {
            case Some(json) =>
                let delta = json.pathString("choices.0.delta.content") ?? ""
                if (delta.size > 0) {
                    sse.sendJson(Json.obj()
                        .put("type", "delta")
                        .put("content", delta)
                        .build())
                }
            case None => ()
        }
        return true
    })

    client.close()
}

/**
 * 本地知识库回复（无需 LLM API）。
 * 根据关键词匹配知识库，生成基于模板的回复。
 */
func localFallbackReply(userMessage: String, context: String): String {
    // 如果有知识上下文，直接基于知识回复
    if (context.size > 0) {
        return context
    }

    // 尝试在知识库中搜索相关展品
    let searchResults = searchExhibits(userMessage)
    if (searchResults.size > 0) {
        match (searchResults.get(0)) {
            case Some(e) =>
                return buildExhibitContext(e)
            case None => ()
        }
    }

    // 尝试匹配展区
    let zones = knowledgeStore.get().pathArray("zones")
    match (zones) {
        case Some(arr) =>
            for (i in 0..arr.size) {
                let zone = arr.get(i)
                match (zone) {
                    case Some(z) =>
                        let name = z.pathString("name") ?? ""
                        let zid = z.pathString("id") ?? ""
                        if (userMessage.contains(name) || userMessage.contains(zid)) {
                            return buildZoneContext(z)
                        }
                    case None => ()
                }
            }
        case None => ()
    }

    // 默认引导
    let greeting = knowledgeStore.get().pathString("museum.greeting") ??
        "欢迎来到中华文明博物馆！我是您的数字人讲解员小文。请告诉我您想了解哪个展区或展品。"
    return greeting
}

/**
 * 将本地回复分段推送，模拟流式效果。
 */
func streamLocalReply(reply: String, sse: SseSender): Unit {
    // 按标点分段
    let chunks = splitByPunctuation(reply)
    for (chunk in chunks) {
        if (chunk.size > 0) {
            sse.sendJson(Json.obj()
                .put("type", "delta")
                .put("content", chunk)
                .build())
        }
    }
    sse.sendJson(Json.obj().put("type", "done").build())
}

/**
 * 按标点符号分段文本（模拟流式推送效果）。
 * 将整段文本按固定字节长度分段推送。
 */
func splitByPunctuation(text: String): ArrayList<String> {
    let result = ArrayList<String>()
    // 按约60字节为一段进行分割（UTF-8中文约20个字符）
    let chunkSize: Int64 = 60
    var pos: Int64 = 0

    while (pos < text.size) {
        var end = pos + chunkSize
        if (end > text.size) {
            end = text.size
        }
        result.add(text[pos..end])
        pos = end
    }

    if (result.size == 0) {
        result.add(text)
    }
    return result
}

// ============================================================
//  前端页面
// ============================================================

let HTML_PAGE = ##"<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>数字人博物馆讲解员</title>
<style>
  * { margin: 0; padding: 0; box-sizing: border-box; }
  body { font-family: 'PingFang SC', 'Microsoft YaHei', sans-serif; background: #0a0a1a; color: #e0e0e0; min-height: 100vh; }

  .app { display: flex; height: 100vh; }

  /* 左侧展区导航 */
  .sidebar { width: 280px; background: linear-gradient(180deg, #12122a 0%, #1a1a3e 100%); border-right: 1px solid #2a2a5a; display: flex; flex-direction: column; }
  .sidebar-header { padding: 24px 20px; border-bottom: 1px solid #2a2a5a; }
  .sidebar-header h1 { font-size: 18px; color: #8b9cf7; margin-bottom: 4px; }
  .sidebar-header p { font-size: 12px; color: #6a6a9a; }
  .zone-list { flex: 1; overflow-y: auto; padding: 12px; }
  .zone-card { padding: 14px 16px; margin-bottom: 8px; background: rgba(139,156,247,0.08); border: 1px solid rgba(139,156,247,0.15); border-radius: 10px; cursor: pointer; transition: all 0.3s; }
  .zone-card:hover { background: rgba(139,156,247,0.18); border-color: rgba(139,156,247,0.4); transform: translateX(4px); }
  .zone-card.active { background: rgba(139,156,247,0.25); border-color: #8b9cf7; }
  .zone-card h3 { font-size: 14px; color: #b0bcf9; margin-bottom: 4px; }
  .zone-card p { font-size: 11px; color: #6a6a9a; line-height: 1.5; }
  .zone-card .highlights { font-size: 10px; color: #8b7acf; margin-top: 6px; }

  /* 中间数字人区域 */
  .main { flex: 1; display: flex; flex-direction: column; }
  .avatar-area { flex: 1; display: flex; flex-direction: column; align-items: center; justify-content: center; position: relative; overflow: hidden; }
  .avatar-bg { position: absolute; width: 100%; height: 100%; background: radial-gradient(ellipse at 50% 40%, #1a1a4a 0%, #0a0a1a 70%); }
  .avatar-circle { width: 180px; height: 180px; border-radius: 50%; background: linear-gradient(135deg, #3a3a8a, #6a5acd); display: flex; align-items: center; justify-content: center; font-size: 72px; box-shadow: 0 0 60px rgba(106,90,205,0.4), 0 0 120px rgba(106,90,205,0.2); position: relative; z-index: 1; transition: all 0.5s; }
  .avatar-circle.speaking { animation: pulse 2s ease-in-out infinite; box-shadow: 0 0 80px rgba(106,90,205,0.6), 0 0 160px rgba(106,90,205,0.3); }
  @keyframes pulse { 0%,100% { transform: scale(1); } 50% { transform: scale(1.05); } }
  .avatar-name { margin-top: 16px; font-size: 16px; color: #8b9cf7; z-index: 1; }
  .avatar-status { font-size: 12px; color: #6a6a9a; z-index: 1; margin-top: 4px; }
  .speaking-indicator { display: none; margin-top: 8px; z-index: 1; }
  .speaking-indicator.active { display: flex; gap: 4px; align-items: center; }
  .speaking-indicator span { width: 4px; height: 16px; background: #8b9cf7; border-radius: 2px; animation: wave 1.2s ease-in-out infinite; }
  .speaking-indicator span:nth-child(2) { animation-delay: 0.1s; }
  .speaking-indicator span:nth-child(3) { animation-delay: 0.2s; }
  .speaking-indicator span:nth-child(4) { animation-delay: 0.3s; }
  @keyframes wave { 0%,100% { height: 6px; } 50% { height: 20px; } }

  /* 讲解文本区域 */
  .speech-area { padding: 0 32px; margin-bottom: 20px; z-index: 1; max-width: 700px; width: 100%; }
  .speech-bubble { background: rgba(139,156,247,0.1); border: 1px solid rgba(139,156,247,0.2); border-radius: 16px; padding: 20px 24px; min-height: 80px; font-size: 15px; line-height: 1.8; color: #d0d8ff; position: relative; }
  .speech-bubble::before { content: ''; position: absolute; top: -8px; left: 50%; transform: translateX(-50%); border-left: 8px solid transparent; border-right: 8px solid transparent; border-bottom: 8px solid rgba(139,156,247,0.2); }
  .cursor-blink { display: inline-block; width: 2px; height: 1em; background: #8b9cf7; animation: blink 1s step-end infinite; vertical-align: text-bottom; margin-left: 2px; }
  @keyframes blink { 50% { opacity: 0; } }

  /* 底部输入区 */
  .input-area { padding: 16px 32px 24px; background: rgba(18,18,42,0.95); border-top: 1px solid #2a2a5a; display: flex; gap: 12px; align-items: center; }
  .input-area input { flex: 1; padding: 14px 20px; background: rgba(139,156,247,0.08); border: 1px solid rgba(139,156,247,0.2); border-radius: 12px; color: #e0e0e0; font-size: 14px; outline: none; transition: border-color 0.3s; }
  .input-area input:focus { border-color: #8b9cf7; }
  .input-area input::placeholder { color: #5a5a8a; }
  .input-area button { padding: 14px 28px; background: linear-gradient(135deg, #6a5acd, #8b9cf7); border: none; border-radius: 12px; color: #fff; font-size: 14px; cursor: pointer; transition: all 0.3s; white-space: nowrap; }
  .input-area button:hover { transform: translateY(-1px); box-shadow: 0 4px 16px rgba(106,90,205,0.4); }
  .input-area button:disabled { opacity: 0.5; cursor: not-allowed; transform: none; }

  /* 右侧展品列表 */
  .exhibit-panel { width: 300px; background: linear-gradient(180deg, #12122a 0%, #1a1a3e 100%); border-left: 1px solid #2a2a5a; display: flex; flex-direction: column; }
  .exhibit-header { padding: 24px 20px; border-bottom: 1px solid #2a2a5a; }
  .exhibit-header h2 { font-size: 16px; color: #8b9cf7; }
  .exhibit-list { flex: 1; overflow-y: auto; padding: 12px; }
  .exhibit-card { padding: 14px 16px; margin-bottom: 8px; background: rgba(139,156,247,0.06); border: 1px solid rgba(139,156,247,0.12); border-radius: 10px; cursor: pointer; transition: all 0.3s; }
  .exhibit-card:hover { background: rgba(139,156,247,0.15); border-color: rgba(139,156,247,0.3); }
  .exhibit-card h4 { font-size: 13px; color: #b0bcf9; margin-bottom: 4px; }
  .exhibit-card .era { font-size: 10px; color: #8b7acf; margin-bottom: 6px; }
  .exhibit-card p { font-size: 11px; color: #6a6a9a; line-height: 1.5; display: -webkit-box; -webkit-line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }
</style>
</head>
<body>
<div class="app">
  <!-- 左侧展区导航 -->
  <div class="sidebar">
    <div class="sidebar-header">
      <h1>🏛️ 中华文明博物馆</h1>
      <p>数字人讲解员 · 小文</p>
    </div>
    <div class="zone-list" id="zoneList"></div>
  </div>

  <!-- 中间数字人 -->
  <div class="main">
    <div class="avatar-area">
      <div class="avatar-bg"></div>
      <div class="avatar-circle" id="avatarCircle">🧑‍🏫</div>
      <div class="avatar-name">讲解员 小文</div>
      <div class="avatar-status" id="avatarStatus">等待您的提问</div>
      <div class="speaking-indicator" id="speakingIndicator">
        <span></span><span></span><span></span><span></span>
      </div>
    </div>
    <div class="speech-area">
      <div class="speech-bubble" id="speechBubble">
        <span id="speechText">欢迎来到中华文明博物馆！我是您的数字人讲解员小文。请告诉我您想了解哪个展区或展品。</span>
        <span class="cursor-blink" id="cursorBlink" style="display:none"></span>
      </div>
    </div>
    <div class="input-area">
      <input type="text" id="userInput" placeholder="请输入您的问题，如：介绍一下后母戊鼎..." autocomplete="off">
      <button id="sendBtn" onclick="sendMessage()">发送</button>
    </div>
  </div>

  <!-- 右侧展品列表 -->
  <div class="exhibit-panel">
    <div class="exhibit-header">
      <h2>📦 展品列表</h2>
    </div>
    <div class="exhibit-list" id="exhibitList">
      <p style="color:#5a5a8a;font-size:12px;padding:20px;">请先选择左侧展区</p>
    </div>
  </div>
</div>

<script>
const BASE = window.location.origin;
let isSpeaking = false;
let currentZoneId = null;

// 初始化：加载展区列表
async function init() {
  try {
    const resp = await fetch(BASE + '/api/zones');
    const data = await resp.json();
    const zones = data.zones || [];
    const list = document.getElementById('zoneList');
    list.innerHTML = '';
    zones.forEach(z => {
      const card = document.createElement('div');
      card.className = 'zone-card';
      card.dataset.zoneId = z.id;
      card.innerHTML = '<h3>' + z.name + '</h3><p>' + z.description + '</p><div class="highlights">重点：' + (z.highlights || []).join(' · ') + '</div>';
      card.onclick = () => selectZone(z.id, card);
      list.appendChild(card);
    });
  } catch(e) { console.error('加载展区失败', e); }

  // 加载全部展品
  try {
    const resp = await fetch(BASE + '/api/exhibits');
    const data = await resp.json();
    renderExhibits(data.exhibits || []);
  } catch(e) { console.error('加载展品失败', e); }

  // 播放开场白
  requestGuideIntro();
}

// 选择展区
async function selectZone(zoneId, card) {
  document.querySelectorAll('.zone-card').forEach(c => c.classList.remove('active'));
  card.classList.add('active');
  currentZoneId = zoneId;

  // 加载该展区展品
  try {
    const resp = await fetch(BASE + '/api/exhibits', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({zone_id: zoneId})
    });
    const data = await resp.json();
    renderExhibits(data.exhibits || []);
  } catch(e) { console.error(e); }

  // 请求展区讲解
  requestZoneGuide(zoneId);
}

// 渲染展品列表
function renderExhibits(exhibits) {
  const list = document.getElementById('exhibitList');
  if (exhibits.length === 0) {
    list.innerHTML = '<p style="color:#5a5a8a;font-size:12px;padding:20px;">暂无展品</p>';
    return;
  }
  list.innerHTML = '';
  exhibits.forEach(e => {
    const card = document.createElement('div');
    card.className = 'exhibit-card';
    card.innerHTML = '<h4>' + e.name + '</h4><div class="era">' + (e.era || '') + '</div><p>' + (e.description || '') + '</p>';
    card.onclick = () => requestExhibitGuide(e.id);
    list.appendChild(card);
  });
}

// 请求开场白（SSE）
async function requestGuideIntro() {
  if (isSpeaking) return;
  setSpeaking(true);
  try {
    const resp = await fetch(BASE + '/api/guide/intro');
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, {stream: true});
      const lines = buffer.split('\\n');
      buffer = lines.pop();
      for (const line of lines) {
        if (line.startsWith('data: ')) {
          const jsonStr = line.substring(6);
          if (jsonStr === '[DONE]') break;
          try {
            const ev = JSON.parse(jsonStr);
            if (ev.type === 'delta') appendSpeech(ev.content);
            if (ev.type === 'done') { setSpeaking(false); }
          } catch(e) {}
        }
      }
    }
  } catch(e) { console.error(e); setSpeaking(false); }
}

// 请求展区讲解（SSE）
async function requestZoneGuide(zoneId) {
  if (isSpeaking) return;
  setSpeaking(true);
  clearSpeech();
  try {
    const resp = await fetch(BASE + '/api/guide/zone', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({zone_id: zoneId})
    });
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, {stream: true});
      const lines = buffer.split('\\n');
      buffer = lines.pop();
      for (const line of lines) {
        if (line.startsWith('data: ')) {
          const jsonStr = line.substring(6);
          if (jsonStr === '[DONE]') break;
          try {
            const ev = JSON.parse(jsonStr);
            if (ev.type === 'delta') appendSpeech(ev.content);
            if (ev.type === 'done') setSpeaking(false);
          } catch(e) {}
        }
      }
    }
  } catch(e) { console.error(e); setSpeaking(false); }
}

// 请求展品讲解（SSE）
async function requestExhibitGuide(exhibitId) {
  if (isSpeaking) return;
  setSpeaking(true);
  clearSpeech();
  try {
    const resp = await fetch(BASE + '/api/guide/exhibit', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({exhibit_id: exhibitId})
    });
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, {stream: true});
      const lines = buffer.split('\\n');
      buffer = lines.pop();
      for (const line of lines) {
        if (line.startsWith('data: ')) {
          const jsonStr = line.substring(6);
          if (jsonStr === '[DONE]') break;
          try {
            const ev = JSON.parse(jsonStr);
            if (ev.type === 'delta') appendSpeech(ev.content);
            if (ev.type === 'done') setSpeaking(false);
          } catch(e) {}
        }
      }
    }
  } catch(e) { console.error(e); setSpeaking(false); }
}

// 发送聊天消息
async function sendMessage() {
  const input = document.getElementById('userInput');
  const msg = input.value.trim();
  if (!msg || isSpeaking) return;
  input.value = '';
  setSpeaking(true);
  clearSpeech();
  try {
    const resp = await fetch(BASE + '/api/chat', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({message: msg})
    });
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (true) {
      const {done, value} = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, {stream: true});
      const lines = buffer.split('\\n');
      buffer = lines.pop();
      for (const line of lines) {
        if (line.startsWith('data: ')) {
          const jsonStr = line.substring(6);
          if (jsonStr === '[DONE]') break;
          try {
            const ev = JSON.parse(jsonStr);
            if (ev.type === 'delta') appendSpeech(ev.content);
            if (ev.type === 'done') setSpeaking(false);
          } catch(e) {}
        }
      }
    }
  } catch(e) { console.error(e); setSpeaking(false); }
}

// 回车发送
document.addEventListener('DOMContentLoaded', () => {
  document.getElementById('userInput').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') sendMessage();
  });
  init();
});

// UI 辅助函数
function setSpeaking(v) {
  isSpeaking = v;
  const circle = document.getElementById('avatarCircle');
  const indicator = document.getElementById('speakingIndicator');
  const status = document.getElementById('avatarStatus');
  const cursor = document.getElementById('cursorBlink');
  const btn = document.getElementById('sendBtn');
  if (v) {
    circle.classList.add('speaking');
    indicator.classList.add('active');
    status.textContent = '正在讲解...';
    cursor.style.display = 'inline-block';
    btn.disabled = true;
  } else {
    circle.classList.remove('speaking');
    indicator.classList.remove('active');
    status.textContent = '等待您的提问';
    cursor.style.display = 'none';
    btn.disabled = false;
  }
}

function clearSpeech() {
  document.getElementById('speechText').textContent = '';
}

function appendSpeech(text) {
  const el = document.getElementById('speechText');
  el.textContent += text;
}
</script>
</body>
</html>"##

// ============================================================
//  主函数：启动服务器
// ============================================================

main() {
    println("==================================================")
    println("  数字人博物馆讲解员 — 基于 CangStream 1.2")
    println("==================================================")
    println()

    // 读取 LLM 环境变量配置
    match (std.os.Env.get("DEEPSEEK_API_KEY")) {
        case Some(v) => llmApiKey = v
        case None => ()
    }
    match (std.os.Env.get("LLM_BASE_URL")) {
        case Some(v) => llmBaseUrl = v
        case None => ()
    }
    match (std.os.Env.get("LLM_MODEL")) {
        case Some(v) => llmModel = v
        case None => ()
    }

    // 加载知识库
    knowledgeStore.load()
    let museumName = knowledgeStore.get().pathString("museum.name") ?? "博物馆"
    println("✓ 知识库已加载：${museumName}")

    // 检查 LLM 配置
    if (llmApiKey.size > 0) {
        println("✓ LLM 已配置：${llmBaseUrl} / ${llmModel}")
    } else {
        println("⚠ 未配置 DEEPSEEK_API_KEY，将使用本地知识库模式")
        println("  提示：设置环境变量 DEEPSEEK_API_KEY=sk-xxx 启用 LLM 对话")
    }
    println()

    // 创建服务器
    let server = JsonServer(8080, host: "0.0.0.0")

    // ==================== 基础 API ====================

    // 服务信息
    server.jsonRoute("/", { _: JsonRequest =>
        JsonResponse.ok(Json.obj()
            .put("name", "数字人博物馆讲解员")
            .put("version", "1.0.0")
            .put("powered_by", "CangStream 1.2")
            .put("museum", museumName)
            .put("endpoints", Json.arr()
                .add("GET  /api/zones - 展区列表")
                .add("GET  /api/exhibits - 展品列表")
                .add("POST /api/exhibits/search - 搜索展品")
                .add("POST /api/chat - 对话（SSE流式）")
                .add("GET  /api/guide/intro - 开场白（SSE流式）")
                .add("POST /api/guide/zone - 展区讲解（SSE流式）")
                .add("POST /api/guide/exhibit - 展品讲解（SSE流式）")
                .add("GET  /page - 前端页面")
                .build())
            .build())
    })

    // 展区列表
    server.jsonRoute("/api/zones", { _: JsonRequest =>
        let zones = knowledgeStore.get().pathArray("zones") ?? JsonArray()
        JsonResponse.ok(Json.obj().put("zones", zones).build())
    })

    // 展品列表（支持 ?zone_id= 筛选）
    server.jsonRoute("/api/exhibits", { req: JsonRequest =>
        let zoneId = req.body.pathString("zone_id") ?? ""
        let exhibits: JsonArray
        if (zoneId.size > 0) {
            exhibits = getExhibitsByZone(zoneId)
        } else {
            exhibits = knowledgeStore.get().pathArray("exhibits") ?? JsonArray()
        }
        JsonResponse.ok(Json.obj().put("exhibits", exhibits).build())
    })

    // 搜索展品
    server.jsonRoute("/api/exhibits/search", { req: JsonRequest =>
        let keyword = req.body.pathString("keyword") ?? ""
        if (keyword.size == 0) {
            return JsonResponse.badRequest("请提供 keyword 参数")
        }
        let results = searchExhibits(keyword)
        JsonResponse.ok(Json.obj()
            .put("keyword", keyword)
            .put("count", results.size)
            .put("exhibits", results)
            .build())
    })

    // ==================== SSE 流式讲解 API ====================

    // 开场白
    server.sseRoute("/api/guide/intro", { _: JsonRequest, sse: SseSender =>
        let greeting = knowledgeStore.get().pathString("museum.greeting") ??
            "欢迎来到中华文明博物馆！我是您的数字人讲解员小文。"
        streamLocalReply(greeting, sse)
    })

    // 展区讲解
    server.sseRoute("/api/guide/zone", { req: JsonRequest, sse: SseSender =>
        let zoneId = req.body.pathString("zone_id") ?? ""
        if (zoneId.size == 0) {
            sse.sendJson(Json.obj().put("type", "delta").put("content", "请选择一个展区。").build())
            sse.sendJson(Json.obj().put("type", "done").build())
            return
        }

        let zoneOpt = findZone(zoneId)
        match (zoneOpt) {
            case Some(zone) =>
                let context = buildZoneContext(zone)
                let name = zone.pathString("name") ?? ""
                callLlmStream("请为参观者介绍${name}，包括展区特色和重点展品。", context, sse)
            case None =>
                sse.sendJson(Json.obj().put("type", "delta").put("content", "未找到该展区。").build())
                sse.sendJson(Json.obj().put("type", "done").build())
        }
    })

    // 展品讲解
    server.sseRoute("/api/guide/exhibit", { req: JsonRequest, sse: SseSender =>
        let exhibitId = req.body.pathString("exhibit_id") ?? ""
        if (exhibitId.size == 0) {
            sse.sendJson(Json.obj().put("type", "delta").put("content", "请选择一件展品。").build())
            sse.sendJson(Json.obj().put("type", "done").build())
            return
        }

        let exhibitOpt = findExhibit(exhibitId)
        match (exhibitOpt) {
            case Some(exhibit) =>
                let context = buildExhibitContext(exhibit)
                let name = exhibit.pathString("name") ?? ""
                callLlmStream("请为参观者详细讲解${name}，让讲解生动有趣。", context, sse)
            case None =>
                sse.sendJson(Json.obj().put("type", "delta").put("content", "未找到该展品。").build())
                sse.sendJson(Json.obj().put("type", "done").build())
        }
    })

    // 对话
    server.sseRoute("/api/chat", { req: JsonRequest, sse: SseSender =>
        let message = req.body.pathString("message") ?? ""
        if (message.size == 0) {
            sse.sendJson(Json.obj().put("type", "delta").put("content", "请输入您的问题。").build())
            sse.sendJson(Json.obj().put("type", "done").build())
            return
        }

        // 搜索相关展品作为上下文
        let results = searchExhibits(message)
        var context = ""
        if (results.size > 0) {
            match (results.get(0)) {
                case Some(e) => context = buildExhibitContext(e)
                case None => ()
            }
        }

        callLlmStream(message, context, sse)
    })

    // ==================== 前端页面 ====================

    server.rawRoute("/page", { ctx: HttpContext =>
        ctx.responseBuilder
            .status(200)
            .header("Content-Type", "text/html; charset=utf-8")
            .body(HTML_PAGE)
    })

    // 启动
    println("🚀 数字人博物馆讲解员启动在 http://0.0.0.0:8080")
    println("📖 前端页面：http://127.0.0.1:8080/page")
    println("📡 API 文档：http://127.0.0.1:8080/")
    println()
    server.run()
}
