package cangstream

import std.collection.*
import std.fs.*
import stdx.encoding.json.*
import cangstream.json.*
import cangstream.http.*
import cangstream.api.*
import cangstream.store.*
import stdx.net.http.*

// ============================================================
//  全局状态
// ============================================================

var knowledgeStore: ?FileStore = None

func getStore(): FileStore {
    match (knowledgeStore) {
        case Some(s) => return s
        case None => throw Exception("知识库未初始化")
    }
}

var llmApiKey = ""
var llmBaseUrl = "https://api.deepseek.com"
var llmModel = "deepseek-chat"

// D-ID 配置（注册 https://studio.d-id.com 获取免费 API Key）
var didApiKey = ""

// ============================================================
//  知识库检索辅助函数
// ============================================================

func findZone(zoneId: String): ?JsonValue {
    let zones = getStore().get().pathArray("zones")
    match (zones) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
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

func findExhibit(exhibitId: String): ?JsonValue {
    let exhibits = getStore().get().pathArray("exhibits")
    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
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

func searchExhibits(keyword: String): JsonArray {
    let exhibits = getStore().get().pathArray("exhibits")
    let result = JsonArray()
    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
                let exhibit = arr.get(i)
                match (exhibit) {
                    case Some(e) =>
                        let name = e.pathString("name") ?? ""
                        let desc = e.pathString("description") ?? ""
                        let era = e.pathString("era") ?? ""
                        let zoneId = e.pathString("zone_id") ?? ""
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

func getExhibitsByZone(zoneId: String): JsonArray {
    let exhibits = getStore().get().pathArray("exhibits")
    let result = JsonArray()
    match (exhibits) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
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

func buildExhibitContext(exhibit: JsonValue): String {
    let name = exhibit.pathString("name") ?? ""
    let era = exhibit.pathString("era") ?? ""
    let desc = exhibit.pathString("description") ?? ""
    let sig = exhibit.pathString("significance") ?? ""
    let fun = exhibit.pathString("fun_fact") ?? ""
    return "[${name}]\n年代: ${era}\n描述: ${desc}\n意义: ${sig}\n趣味知识: ${fun}"
}

func buildZoneContext(zone: JsonValue): String {
    let name = zone.pathString("name") ?? ""
    let desc = zone.pathString("description") ?? ""
    let intro = zone.pathString("guide_intro") ?? ""
    let highlights = zone.pathArray("highlights")
    var hlText = ""
    match (highlights) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
                match (arr.get(i)) {
                    case Some(v) =>
                        match (v.kind()) {
                            case JsonKind.JsString =>
                                hlText = hlText + v.asString().getValue() + " "
                            case _ => ()
                        }
                    case None => ()
                }
            }
        case None => ()
    }
    return "[${name}]\n简介: ${desc}\n讲解导语: ${intro}\n重点展品: ${hlText}"
}

// ============================================================
//  LLM 调用辅助
// ============================================================

let SYSTEM_PROMPT = "你是中华文明博物馆的数字人讲解员小文。你的职责是为参观者讲解展品和展区，回答关于展品、历史、文化的问题，用通俗易懂的语言解释专业知识。回答控制在200字以内，简洁有力。"

func callLlm(userMessage: String, context: String): String {
    if (llmApiKey.size == 0) {
        return localFallbackReply(userMessage, context)
    }

    let headers = HashMap<String, String>()
    headers.add("Authorization", "Bearer ${llmApiKey}")

    let client = JsonClient(llmBaseUrl, headers, timeoutSeconds: 60)

    let messages = Json.arr()
        .add(Json.obj().put("role", "system").put("content", SYSTEM_PROMPT).build())

    if (context.size > 0) {
        messages.add(Json.obj()
            .put("role", "system")
            .put("content", "以下是相关知识库信息: ${context}")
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

func callLlmStream(userMessage: String, context: String, sse: SseSender): Unit {
    if (llmApiKey.size == 0) {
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
            .put("content", "以下是相关知识库信息: ${context}")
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

func localFallbackReply(userMessage: String, context: String): String {
    if (context.size > 0) {
        return context
    }

    let searchResults = searchExhibits(userMessage)
    if (searchResults.size() > 0) {
        match (searchResults.get(0)) {
            case Some(e) =>
                return buildExhibitContext(e)
            case None => ()
        }
    }

    let zones = getStore().get().pathArray("zones")
    match (zones) {
        case Some(arr) =>
            for (i in 0..arr.size()) {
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

    let greeting = getStore().get().pathString("museum.greeting") ??
        "欢迎来到中华文明博物馆！我是您的数字人讲解员小文。"
    return greeting
}

func streamLocalReply(reply: String, sse: SseSender): Unit {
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

func splitByPunctuation(text: String): ArrayList<String> {
    let result = ArrayList<String>()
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
//  D-ID 数字人 API 调用
// ============================================================

func createDidTalk(text: String): String {
    let headers = HashMap<String, String>()
    headers.add("Authorization", "Basic ${didApiKey}")
    headers.add("Content-Type", "application/json")

    let client = JsonClient("https://api.d-id.com", headers, timeoutSeconds: 120)

    let req = Json.obj()
        .put("source_url", "https://d-id-public-bucket.s3.us-west-2.amazonaws.com/alice.jpg")
        .put("script", Json.obj()
            .put("type", "text")
            .put("input", text)
            .put("provider", Json.obj()
                .put("type", "microsoft")
                .put("voice_id", "zh-CN-XiaoxiaoNeural")
                .build())
            .build())
        .put("config", Json.obj()
            .put("fluent", true)
            .put("pad_audio", 0.0)
            .build())
        .build()

    let resp = client.post("/talks", req)
    client.close()

    if (resp.isSuccess()) {
        return resp.body.pathString("id") ?? ""
    }
    println("D-ID 创建 talk 失败: ${resp.body.toJsonString()}")
    return ""
}

func getDidTalkStatus(talkId: String): String {
    let headers = HashMap<String, String>()
    headers.add("Authorization", "Basic ${didApiKey}")

    let client = JsonClient("https://api.d-id.com", headers, timeoutSeconds: 30)
    let resp = client.get("/talks/${talkId}")
    client.close()

    if (resp.isSuccess()) {
        let status = resp.body.pathString("status") ?? ""
        if (status == "done") {
            return resp.body.pathString("result_url") ?? ""
        }
    }
    return ""
}

// ============================================================
//  读取前端 HTML 文件
// ============================================================

func readHtmlPage(): String {
    let bytes = File.readFrom("data/page.html")
    return String.fromUtf8(bytes)
}

// ============================================================
//  主函数
// ============================================================

main(): Int64 {
    try {
        runServer()
    } catch (e: Exception) {
        println("运行出错: ${e.message}")
        return 1
    }
    return 0
}

func runServer(): Unit {
    // 初始化知识库
    knowledgeStore = Some(FileStore("data/museum_knowledge.json"))
    getStore().load()
    let museumName = getStore().get().pathString("museum.name") ?? "博物馆"
    println("知识库已加载: ${museumName}")

    // 创建服务器
    let server = JsonServer(8080, host: "0.0.0.0")

    // 服务信息
    server.jsonRoute("/", { _: JsonRequest =>
        JsonResponse.ok(Json.obj()
            .put("name", "数字人博物馆讲解员")
            .put("version", "1.0.0")
            .put("museum", museumName)
            .put("did_enabled", didApiKey.size > 0)
            .build())
    })

    // 展区列表
    server.jsonRoute("/api/zones", { _: JsonRequest =>
        let zones = getStore().get().pathArray("zones") ?? JsonArray()
        JsonResponse.ok(Json.obj().put("zones", zones).build())
    })

    // 展品列表
    server.jsonRoute("/api/exhibits", { req: JsonRequest =>
        let zoneId = req.body.pathString("zone_id") ?? ""
        let exhibits: JsonArray
        if (zoneId.size > 0) {
            exhibits = getExhibitsByZone(zoneId)
        } else {
            exhibits = getStore().get().pathArray("exhibits") ?? JsonArray()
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
            .put("count", results.size())
            .put("exhibits", results)
            .build())
    })

    // 开场白
    server.sseRoute("/api/guide/intro", { _: JsonRequest, sse: SseSender =>
        let greeting = getStore().get().pathString("museum.greeting") ??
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

        let results = searchExhibits(message)
        var context = ""
        if (results.size() > 0) {
            match (results.get(0)) {
                case Some(e) => context = buildExhibitContext(e)
                case None => ()
            }
        }

        callLlmStream(message, context, sse)
    })

    // D-ID 数字人：创建 talk
    server.jsonRoute("/api/avatar/create", { req: JsonRequest =>
        let text = req.body.pathString("text") ?? ""
        if (text.size == 0) {
            return JsonResponse.badRequest("请提供 text 参数")
        }
        if (didApiKey.size == 0) {
            return JsonResponse.ok(Json.obj()
                .put("error", "D-ID API Key 未配置")
                .put("hint", "请在 main.cj 中设置 didApiKey")
                .build())
        }
        let talkId = createDidTalk(text)
        if (talkId.size == 0) {
            return JsonResponse.ok(Json.obj().put("error", "创建数字人视频失败").build())
        }
        JsonResponse.ok(Json.obj().put("talk_id", talkId).build())
    })

    // D-ID 数字人：查询 talk 状态
    server.jsonRoute("/api/avatar/status", { req: JsonRequest =>
        let talkId = req.body.pathString("talk_id") ?? ""
        if (talkId.size == 0) {
            return JsonResponse.badRequest("请提供 talk_id 参数")
        }
        let resultUrl = getDidTalkStatus(talkId)
        if (resultUrl.size > 0) {
            JsonResponse.ok(Json.obj().put("status", "done").put("video_url", resultUrl).build())
        } else {
            JsonResponse.ok(Json.obj().put("status", "pending").build())
        }
    })

    // 前端页面（从文件读取）
    server.rawRoute("/page", { ctx: HttpContext =>
        let html = readHtmlPage()
        ctx.responseBuilder
            .status(200)
            .header("Content-Type", "text/html; charset=utf-8")
            .body(html)
    })

    println("数字人博物馆讲解员启动在 http://0.0.0.0:8080")
    println("前端页面: http://127.0.0.1:8080/page")
    if (didApiKey.size > 0) {
        println("D-ID 数字人: 已启用")
    } else {
        println("D-ID 数字人: 未启用（需配置 didApiKey）")
    }
    server.run()
}
