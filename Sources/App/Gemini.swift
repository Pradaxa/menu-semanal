import Foundation

// MARK: - Cliente Gemini (misma lógica que la web app)

enum GeminiError: LocalizedError {
    case noKey
    case connection(String)
    case http(Int, String)
    case rateLimited(String, Double?, Bool)
    case invalidJSON(String)
    case noModels

    var errorDescription: String? {
        switch self {
        case .noKey: return "Pega tu clave de Gemini en Ajustes."
        case .connection(let m): return m
        case .http(let code, let what): return "\(what): error HTTP \(code)."
        case .rateLimited(let model, _, _): return "\(model): error HTTP 429."
        case .invalidJSON(let model): return "\(model): JSON inválido"
        case .noModels: return "models.list respondió, pero no anuncia ningún modelo Gemini de texto con generateContent para esta clave."
        }
    }
}

enum Gemini {
    private static var modelCache: (key: String, at: Date, names: [String])?
    private static let modelsUDKey = "gemini.models.v2"
    private static let lastGoodUDKey = "gemini.lastgood.v1"
    private static let modelsTTL: TimeInterval = 24 * 3600

    /// Huella FNV-1a de la clave, para no guardar la clave en UserDefaults
    static func keyFingerprint(_ key: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in key.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return String(h, radix: 16)
    }

    /// Ordena los modelos de mejor a peor: pro > flash > flash-lite; estable antes que preview
    static func rankModels(_ names: [String]) -> [String] {
        func rank(_ name: String) -> Int {
            var r = 50
            if name.contains("pro") { r = 0 }
            else if name.contains("flash-lite") { r = 20 }
            else if name.contains("flash") { r = 10 }
            if name.contains("preview") || name.contains("exp") { r += 5 }
            if name.contains("omni") || name.contains("latest") { r += 8 } // alias/variantes raras: después de los estables
            if name.contains("customtools") { r += 2 } // variante: misma familia, va después de la base
            return r
        }
        return names.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            return a.compare(b, options: .numeric) == .orderedDescending
        }
    }

    /// Candidatos a probar: siempre primero el mejor disponible;
    /// el último que funcionó va segundo como respaldo rápido.
    static func candidateOrder(models: [String], lastGood: String?, limit: Int) -> [String] {
        var ordered = models
        if let last = lastGood, let i = ordered.firstIndex(of: last), i > 0 {
            ordered.remove(at: i)
            if ordered.count > 1 { ordered.insert(last, at: 1) }
        }
        return Array(ordered.prefix(limit))
    }

    /// Reparte los candidatos entre familias (pro, flash, flash-lite) para que los pro
    /// (cuota gratuita casi nula) no ocupen todos los huecos y los flash sí se prueben.
    static func diversifiedCandidates(models: [String], lastGood: String?, limit: Int) -> [String] {
        // Como la webapp: flash-lite primero (más cuota gratuita), luego flash y los pro al final
        let ordered = rankModels(models)
        func tier(_ n: String) -> Int { n.contains("pro") ? 2 : (n.contains("flash-lite") ? 0 : 1) }
        var out: [String] = []
        if let last = lastGood, ordered.contains(last), tier(last) < 2 { out.append(last) }
        for t in 0..<3 { for m in ordered where tier(m) == t && !out.contains(m) { out.append(m) } }
        return Array(out.prefix(limit))
    }

    /// Motivo legible de un fallo (para el aviso de diagnóstico)
    static func describe(_ error: Error) -> String {
        if case GeminiError.http(let code, _) = error { return "HTTP \(code)" }
        if case GeminiError.invalidJSON = error { return "sin texto utilizable" }
        if let u = error as? URLError {
            switch u.code {
            case .timedOut: return "tiempo agotado"
            case .notConnectedToInternet, .networkConnectionLost: return "sin conexión"
            default: return "red (\(u.code.rawValue))"
            }
        }
        return "error"
    }

    static var lastGoodModel: String? {
        get { UserDefaults.standard.string(forKey: lastGoodUDKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastGoodUDKey) }
    }

    private static func persistModels(_ names: [String], for key: String) {
        UserDefaults.standard.set(["hash": keyFingerprint(key),
                                   "at": Date().timeIntervalSince1970,
                                   "names": names] as [String: Any], forKey: modelsUDKey)
    }

    private static func persistedModels(for key: String) -> [String]? {
        guard let d = UserDefaults.standard.dictionary(forKey: modelsUDKey),
              d["hash"] as? String == keyFingerprint(key),
              let at = d["at"] as? TimeInterval,
              Date().timeIntervalSince1970 - at < modelsTTL,
              let names = d["names"] as? [String], !names.isEmpty else { return nil }
        return names
    }

    /// Extrae el retryDelay del cuerpo de error de Google (RetryInfo), tope 65 s
    /// (la ventana del límite por minuto puede llegar a ~60 s)
    static func parseRetryDelay(_ data: Data) -> Double? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = obj["error"] as? [String: Any],
              let details = error["details"] as? [[String: Any]] else { return nil }
        for d in details {
            guard let type = d["@type"] as? String, type.contains("RetryInfo"),
                  let delay = d["retryDelay"] as? String else { continue }
            let trimmed = delay.hasSuffix("s") ? String(delay.dropLast()) : delay
            if let s = Double(trimmed), s > 0 { return min(s, 65) }
        }
        return nil
    }

    /// ¿Es un 429 de cuota DIARIA agotada (QuotaFailure per_day)?
    /// El diario no se arregla esperando un minuto: hay que saltar a otro modelo.
    static func parseQuotaIsDaily(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = obj["error"] as? [String: Any],
              let details = error["details"] as? [[String: Any]] else { return false }
        for d in details {
            guard let type = d["@type"] as? String, type.contains("QuotaFailure"),
                  let violations = d["violations"] as? [[String: Any]] else { continue }
            for v in violations {
                if let metric = v["quotaMetric"] as? String, metric.contains("per_day") { return true }
            }
        }
        return false
    }

    struct ModelsResponse: Decodable {
        struct Model: Decodable {
            var name: String?
            var supportedGenerationMethods: [String]?
        }
        var models: [Model]?
        var nextPageToken: String?
    }

    /// mgDiscoverModels
    static func discoverModels(_ key: String, refresh: Bool = false) throws -> [String] {
        if !refresh {
            if let cache = modelCache, cache.key == key,
               Date().timeIntervalSince(cache.at) < 300 {
                return cache.names
            }
            if let persisted = persistedModels(for: key) {
                modelCache = (key, Date(), persisted)
                return persisted
            }
        }
        var token = ""
        var all: [ModelsResponse.Model] = []
        for page in 0..<10 {
            var urlString = "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000"
            if !token.isEmpty {
                urlString += "&pageToken=" + (token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token)
            }
            var req = URLRequest(url: URL(string: urlString)!)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            req.timeoutInterval = 15
            let (data, response) = try URLSession.shared.synchronousDataTask(with: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                switch code {
                case 429: throw GeminiError.http(429, "models.list: cuota o límite de solicitudes alcanzado")
                case 400, 401, 403: throw GeminiError.http(code, "models.list: Gemini no acepta la clave o sus permisos")
                default: throw GeminiError.http(code, "models.list")
                }
            }
            let parsed = (try? JSONDecoder().decode(ModelsResponse.self, from: data)) ?? ModelsResponse(models: [], nextPageToken: nil)
            all.append(contentsOf: parsed.models ?? [])
            token = parsed.nextPageToken ?? ""
            if token.isEmpty { break }
            if page == 9 { throw GeminiError.connection("models.list: lista incompleta. Vuelve a intentarlo.") }
        }
        let excluded = try! NSRegularExpression(pattern: "image|audio|tts|live|robotics|computer|embedding|vision", options: .caseInsensitive)
        let valid = try! NSRegularExpression(pattern: "^models/gemini-[a-z0-9.-]+$", options: .caseInsensitive)
        var names = Set<String>()
        for m in all {
            guard let name = m.name,
                  m.supportedGenerationMethods?.contains("generateContent") == true,
                  valid.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil,
                  excluded.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil else { continue }
            names.insert(name.replacingOccurrences(of: "models/", with: ""))
        }
        let sorted = rankModels(Array(names))
        if sorted.isEmpty { throw GeminiError.noModels }
        modelCache = (key, Date(), sorted)
        persistModels(sorted, for: key)
        return sorted
    }

    struct GenerateResponse: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable { var text: String? }
                var parts: [Part]?
            }
            var content: Content?
        }
        var candidates: [Candidate]?
    }

    /// mgCall
    static func call(model: String, key: String, prompt: String, schema: [String: Any]? = nil, timeout: TimeInterval = 30, thinking: Bool = false) throws -> String {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = timeout
        // Como la webapp: temperatura 0.4 y tope de salida; y sin "pensar" (más rápido y menos cuota)
        var generationConfig: [String: Any] = ["responseMimeType": "application/json",
                                               "temperature": 0.4, "maxOutputTokens": 8192]
        if thinking {
            if model.hasPrefix("gemini-2.5") && !model.contains("pro") {
                generationConfig["thinkingConfig"] = ["thinkingBudget": 0]
            } else if model.hasPrefix("gemini-3") {
                generationConfig["thinkingConfig"] = ["thinkingLevel": "low"]
            }
        }
        if let schema = schema { generationConfig["responseSchema"] = schema }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": generationConfig,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try URLSession.shared.synchronousDataTask(with: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            if code == 429 { throw GeminiError.rateLimited(model, parseRetryDelay(data), parseQuotaIsDaily(data)) }
            throw GeminiError.http(code, model)
        }
        guard let parsed = try? JSONDecoder().decode(GenerateResponse.self, from: data) else {
            throw GeminiError.invalidJSON(model)
        }
        let text = parsed.candidates?.first?.content?.parts?.compactMap { $0.text }.joined() ?? ""
        if text.isEmpty { throw GeminiError.invalidJSON(model) }
        return text
    }

    static func parseJSON(_ text: String) -> [String: Any]? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            t = t.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let data = t.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    /// Y1: el prompt del menú (mismo contenido que la web app)
    static func menuPrompt(dishes: [Dish], history: [WeekMenu], learning: Learning, weekKey: String, fixed: [Slot]) -> String {
        let byId = Dictionary(uniqueKeysWithValues: dishes.map { ($0.id, $0) })
        let season = Week.season(of: weekKey)
        let bias = Engine.mealBias(history)
        let recent = history
            .filter { $0.weekKey != weekKey }
            .sorted { $0.weekKey > $1.weekKey }
            .prefix(2)
            .flatMap { $0.slots.compactMap { byId[$0.dishId]?.name } }
        func liked(_ id: String) -> Double {
            0.12 * Double(learning.kept[id] ?? 0) + 0.35 * Double(learning.added[id] ?? 0) - 0.4 * Double(learning.removed[id] ?? 0)
        }
        let likes = dishes.filter { liked($0.id) > 0.3 }.sorted { liked($0.id) > liked($1.id) }.prefix(6).map { $0.name }
        let dislikes = dishes.filter { liked($0.id) < -0.3 }.sorted { liked($0.id) < liked($1.id) }.prefix(6).map { $0.name }
        let available = dishes
            .filter { d in d.timesPerWeek > 0 && (Engine.seasonsOf(d).contains("all") || Engine.seasonsOf(d).contains(season)) }
            .map { d in "\(d.id): \(d.name) | categorías: \(d.tags.joined(separator: ", ")) | momento: \(bias[d.id] ?? d.meal) | máx \(d.timesPerWeek)/semana" }

        var lines: [String] = [
            "Eres un planificador de menús semanales. Genera un menú de lunes a domingo, comida y cena (14 turnos), usando SOLO los platos de la lista, referenciados por su id.",
            "Estación actual: \(season).",
            "Reglas obligatorias:",
            "- El \"máx N/semana\" de cada plato es solo un máximo: puedes usarlo menos veces o ninguna, pero nunca más de N.",
            "- Si un plato aparece más de una vez en la semana, dos apariciones seguidas suyas deben estar como mucho a 2 días de distancia (cocina en cantidad grande y come las sobras pronto). Si no puedes respetarlo, usa ese plato solo una vez.",
            "- Respeta el momento: \"comida\" solo en comida, \"cena\" solo en cena, \"ambas\" en cualquiera.",
            "- El mismo día, la comida y la cena no pueden compartir ninguna categoría (nada de pasta con pasta, ni dos ensaladas, etc.).",
        ]
        if !fixed.isEmpty {
            let desc = fixed.map { s -> [String: Any] in
                let name: String
                if s.dishId == SpecialSlot.fuera { name = "Comer fuera" }
                else if s.dishId == SpecialSlot.sobras { name = "Sobras" }
                else if s.dishId == SpecialSlot.vacio { name = "Vacío intencional" }
                else { name = byId[s.dishId]?.name ?? s.dishId }
                return ["day": s.day, "meal": s.meal, "dishId": s.dishId, "name": name]
            }
            let json = (try? JSONSerialization.data(withJSONObject: desc)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            lines.append("- Turnos ya decididos e intocables (día 0 = lunes). Respeta exactamente estos ids y completa SOLO los demás: " + json)
        }
        lines.append(contentsOf: [
            "- El menú debe ser variado y equilibrado a lo largo de la semana.",
            "- Sigue las recomendaciones de alimentación saludable de la guía oficial española (Ministerio de Sanidad): a lo largo de la semana, pescado 3-4 veces, legumbres 2-4 veces, carne magra o ave y huevos 3-4 veces cada uno, con la carne roja y procesada lo mínimo, y verdura o ensalada en la mayoría de comidas y cenas. Úsalo como guía cuando la lista de platos lo permita; si los platos no dan para ello, no pasa nada.",
            "- Cenas algo más ligeras que la comida: prefiere para la cena platos con verdura, pescado, huevo o ensalada, y deja la pasta, el arroz y la patata sobre todo para la comida. Es solo una preferencia suave: si los gustos aprendidos (más abajo) o la lista de platos piden otra cosa, manda lo que él prefiere.",
        ])
        if !recent.isEmpty {
            lines.append("- Evita en lo posible estos platos, que salieron en semanas recientes: \(recent.joined(separator: ", ")).")
        }
        if !likes.isEmpty {
            lines.append("- Preferencias aprendidas: le gustan y conviene priorizar: \(likes.joined(separator: ", ")).")
        }
        if !dislikes.isEmpty {
            lines.append("- Suele cambiar estos platos por otros, ponlos menos: \(dislikes.joined(separator: ", ")).")
        }
        lines.append("Platos disponibles:")
        lines.append(contentsOf: available)
        lines.append("Responde ÚNICAMENTE con JSON válido, sin texto adicional, con esta forma: {\"menu\":[{\"day\":0,\"lunch\":\"id\",\"dinner\":\"id\"}, ..., {\"day\":6,\"lunch\":\"id\",\"dinner\":\"id\"}]} donde day 0 es lunes y day 6 es domingo. En los turnos ya decididos conserva exactamente su id, incluidos los ids especiales de comer fuera y sobras.")
        return lines.joined(separator: " ")
    }

    /// V1: valida la respuesta de la IA
    /// Motivo de la última validación fallida (diagnóstico y corrección)
    static var lastValidationFailure = ""
    static func rejected(_ reason: String) -> [Slot]? {
        lastValidationFailure = reason
        return nil
    }

    static func validateMenu(_ json: [String: Any], dishes: [Dish], weekKey: String, fixed: [Slot], history: [WeekMenu]) -> [Slot]? {
        guard let rows = json["menu"] as? [[String: Any]], rows.count == 7 else { return rejected("no trae exactamente 7 días") }
        let byId = Dictionary(uniqueKeysWithValues: dishes.map { ($0.id, $0) })
        let bias = Engine.mealBias(history)
        let eligible = Engine.eligible(dishes, weekKey)
        func fixedSlot(_ day: Int, _ meal: String) -> Slot? {
            fixed.first { $0.day == day && $0.meal == meal }
        }
        guard Set(rows.compactMap { $0["day"] as? Int }).count == 7 else { return rejected("días repetidos o ausentes") }
        var out: [Slot] = []
        for row in rows {
            guard let day = row["day"] as? Int, day >= 0, day <= 6 else { return rejected("día fuera de rango") }
            for (meal, key) in [("comida", "lunch"), ("cena", "dinner")] {
                if let f = fixedSlot(day, meal) {
                    out.append(f)
                    continue
                }
                guard let id = row[key] as? String, id != "fuera", let dish = byId[id] else {
                    return rejected("plato inexistente o no válido: \(((row[key] as? String) ?? "?").prefix(40))")
                }
                guard eligible.contains(where: { $0.id == id }) else { return rejected("plato fuera de temporada o no permitido: \(id.prefix(40))") }
                guard dish.meal == "ambas" || dish.meal == meal else { return rejected("plato en un momento que no le corresponde") }
                if let b = bias[id], b != meal { return rejected("plato en un momento que no le corresponde") }
                out.append(Slot(day: day, meal: meal, dishId: id))
            }
        }
        var byDish: [String: [Int]] = [:]
        for s in out where !SpecialSlot.isSpecial(s.dishId) {
            byDish[s.dishId, default: []].append(s.day)
        }
        for (id, days) in byDish {
            guard let dish = byId[id] else { return rejected("plato inexistente") }
            let fixedCount = fixed.filter { $0.dishId == id }.count
            if days.count > max(dish.timesPerWeek, fixedCount) { return rejected("plato repetido más veces de su máximo semanal") }
            let sorted = days.sorted()
            for i in 1..<sorted.count {
                if sorted[i] - sorted[i - 1] > 2 {
                    let bothFixed = fixed.contains { $0.dishId == id && $0.day == sorted[i] }
                        && fixed.contains { $0.dishId == id && $0.day == sorted[i - 1] }
                    if !bothFixed { return rejected("el mismo plato separado más de 2 días") }
                }
            }
        }
        for day in 0..<7 {
            let lunch = out.first { $0.day == day && $0.meal == "comida" }
            let dinner = out.first { $0.day == day && $0.meal == "cena" }
            let bothFixed = fixedSlot(day, "comida") != nil && fixedSlot(day, "cena") != nil
            if !bothFixed, let l = lunch, let d = dinner {
                let lunchTags = Set(byId[l.dishId]?.tags ?? [])
                if (byId[d.dishId]?.tags ?? []).contains(where: { lunchTags.contains($0) }) { return rejected("comida y cena con la misma categoría el mismo día") }
            }
        }
        return out
    }


    // MARK: - Robustez: reintento ante 5xx y modelos que dan 404
    static let deadUDKey = "gemini.deadModels"
    static func deadModels() -> Set<String> {
        let d = (UserDefaults.standard.dictionary(forKey: deadUDKey) as? [String: Double]) ?? [:]
        let now = Date().timeIntervalSince1970
        return Set(d.filter { now - $0.value < 7 * 86400 }.keys)
    }
    static func markDead(_ model: String) {
        var d = (UserDefaults.standard.dictionary(forKey: deadUDKey) as? [String: Double]) ?? [:]
        d[model] = Date().timeIntervalSince1970
        UserDefaults.standard.set(d, forKey: deadUDKey)
    }
    /// Como `call`, pero ante un 5xx (503 "saturado") o un corte de red repite una vez tras una pausa corta
    static func callResilient(model: String, key: String, prompt: String, schema: [String: Any]? = nil,
                              timeout: TimeInterval = 45, thinking: Bool = true) throws -> String {
        do {
            return try call(model: model, key: key, prompt: prompt, schema: schema, timeout: timeout, thinking: thinking)
        } catch GeminiError.http(let code, _) where code >= 500 {
            Thread.sleep(forTimeInterval: 2.5)
            return try call(model: model, key: key, prompt: prompt, schema: schema, timeout: timeout, thinking: thinking)
        } catch let u as URLError where u.code == .networkConnectionLost || u.code == .timedOut {
            Thread.sleep(forTimeInterval: 1.5)
            return try call(model: model, key: key, prompt: prompt, schema: schema, timeout: timeout, thinking: thinking)
        }
    }

    /// Repara un menú casi bueno de la IA: conserva los turnos válidos y rellena los que incumplen
    /// las reglas (id inventado, plato muy separado, misma categoría...) con platos válidos.
    static func repairMenu(_ json: [String: Any], dishes: [Dish], weekKey: String, fixed: [Slot], history: [WeekMenu]) -> [Slot]? {
        guard let rows = json["menu"] as? [[String: Any]], rows.count == 7 else { return nil }
        let byId = Dictionary(uniqueKeysWithValues: dishes.map { ($0.id, $0) })
        let eligible = Engine.eligible(dishes, weekKey)
        let eligibleIds = Set(eligible.map { $0.id })
        let bias = Engine.mealBias(history)
        func norm(_ t: String) -> String {
            t.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespaces).lowercased()
        }
        var byName: [String: String] = [:]
        for d in dishes { byName[norm(d.name)] = d.id; byName[norm(d.id)] = d.id }
        func fixedSlot(_ day: Int, _ meal: String) -> Slot? { fixed.first { $0.day == day && $0.meal == meal } }
        func mealOK(_ d: Dish, _ meal: String) -> Bool {
            (d.meal == "ambas" || d.meal == meal) && !(bias[d.id].map { $0 != meal } ?? false)
        }
        var grid: [Int: [String: String]] = [:] // day -> meal -> dishId
        var holes: [(Int, String)] = []
        var seenDays = Set<Int>()
        for row in rows {
            guard let day = row["day"] as? Int, (0...6).contains(day), !seenDays.contains(day) else { return nil }
            seenDays.insert(day)
            for (meal, key) in [("comida", "lunch"), ("cena", "dinner")] {
                if let f = fixedSlot(day, meal) { grid[day, default: [:]][meal] = f.dishId; continue }
                var id = row[key] as? String
                if let i = id, byId[i] == nil, let m = byName[norm(i)] { id = m }
                if let i = id, let d = byId[i], eligibleIds.contains(i), mealOK(d, meal) {
                    grid[day, default: [:]][meal] = i
                } else { holes.append((day, meal)) }
            }
        }
        guard seenDays.count == 7 else { return nil }
        func order(_ day: Int, _ meal: String) -> Int { day * 2 + (meal == "cena" ? 1 : 0) }
        func daysOf(_ id: String, excluding: (Int, String)? = nil) -> [Int] {
            var out: [Int] = []
            for (dd, m) in grid { for (mm, v) in m where v == id {
                if let e = excluding, e.0 == dd, e.1 == mm { continue }
                out.append(dd) } }
            return out.sorted()
        }
        func fitsRules(_ id: String, day: Int, meal: String) -> Bool {
            guard let d = byId[id] else { return false }
            if SpecialSlot.isSpecial(id) { return true }
            let used = daysOf(id, excluding: (day, meal))
            let fixedCount = fixed.filter { $0.dishId == id }.count
            if used.count + 1 > max(d.timesPerWeek, fixedCount) { return false }
            let all = (used + [day]).sorted()
            for i in 1..<max(all.count, 1) where all[i] - all[i - 1] > 2 { return false }
            let other = meal == "comida" ? "cena" : "comida"
            if let oid = grid[day]?[other], let od = byId[oid] {
                if Set(od.tags).intersection(d.tags).isEmpty == false { return false }
            }
            return true
        }
        // Quita los turnos válidos por separado pero que rompen reglas entre sí
        for day in 0..<7 { for meal in ["comida", "cena"] {
            guard let id = grid[day]?[meal], fixedSlot(day, meal) == nil else { continue }
            if !fitsRules(id, day: day, meal: meal) { grid[day]?[meal] = nil; holes.append((day, meal)) }
        } }
        if holes.count > 8 { return nil }
        holes.sort { order($0.0, $0.1) < order($1.0, $1.1) }
        for (day, meal) in holes {
            let cands = eligible.filter { mealOK($0, meal) && fitsRules($0.id, day: day, meal: meal) }
            guard let pick = cands.min(by: { a, b in
                let ua = daysOf(a.id).count, ub = daysOf(b.id).count
                if ua != ub { return ua < ub }
                return a.name < b.name
            }) else { return nil }
            grid[day, default: [:]][meal] = pick.id
        }
        var out: [Slot] = []
        for day in 0..<7 { for meal in ["comida", "cena"] {
            guard let id = grid[day]?[meal] else { return nil }
            out.append(Slot(day: day, meal: meal, dishId: id))
        } }
        let rebuilt: [String: Any] = ["menu": (0..<7).map { d in
            ["day": d, "lunch": grid[d]?["comida"] ?? "", "dinner": grid[d]?["cena"] ?? ""] as [String: Any] }]
        return validateMenu(rebuilt, dishes: dishes, weekKey: weekKey, fixed: fixed, history: history) != nil ? out : nil
    }

    /// j0: genera un menú con IA gastando las mínimas llamadas posibles:
    /// primero el mejor modelo disponible y, si el límite por minuto salta (429),
    /// espera lo que pida Google y reintenta antes de pasar al siguiente modelo.
    static func generateMenu(apiKey: String, dishes: [Dish], history: [WeekMenu], learning: Learning,
                             weekKey: String, fixed: [Slot],
                             progress: ((Double, String) -> Void)? = nil) throws -> WeekMenu {
        func report(_ p: Double, _ m: String) { progress?(min(max(p, 0), 1), m) }
        report(0.05, "Preparando el encargo para la IA…")
        if persistedModels(for: apiKey) == nil && modelCache?.key != apiKey {
            report(0.10, "Consultando los modelos de tu clave…")
        }
        let models = try discoverModels(apiKey)
        let dead = deadModels()
        let candidates = diversifiedCandidates(models: models.filter { !dead.contains($0) }, lastGood: lastGoodModel, limit: 6)
        let prompt = menuPrompt(dishes: dishes, history: history, learning: learning, weekKey: weekKey, fixed: fixed)
        let maxCalls = 9
        var calls = 0
        // Esquema de respuesta: los ids solo pueden ser platos válidos (evita ids inventados)
        let validIds = Engine.eligible(dishes, weekKey).map { $0.id } + fixed.map { $0.dishId }
        let idEnum = Array(Set(validIds)).sorted()
        let menuSchema: [String: Any] = [
            "type": "OBJECT",
            "properties": ["menu": ["type": "ARRAY", "minItems": 7, "maxItems": 7, "items": [
                "type": "OBJECT",
                "properties": [
                    "day": ["type": "INTEGER"],
                    "lunch": ["type": "STRING", "enum": idEnum],
                    "dinner": ["type": "STRING", "enum": idEnum],
                ],
                "required": ["day", "lunch", "dinner"],
            ]]],
            "required": ["menu"],
        ]
        var useSchema = true
        // Con esquema (ids acotados); si Google lo rechaza (400), se repite sin esquema
        var useThinkingCfg = true
        func attempt(_ model: String, _ text: String) throws -> String {
            // Ante un 400 se simplifica la petición: primero sin esquema, luego sin ajuste de pensamiento
            for _ in 0..<3 {
                do {
                    return try callResilient(model: model, key: apiKey, prompt: text,
                                             schema: useSchema ? menuSchema : nil, timeout: 45, thinking: useThinkingCfg)
                } catch GeminiError.http(let code, _) where code == 400 {
                    if useSchema { useSchema = false }
                    else if useThinkingCfg { useThinkingCfg = false }
                    else { throw GeminiError.http(code, model) }
                }
            }
            throw GeminiError.http(400, model)
        }
        var sawDailyQuota = false
        var sawMinuteQuota = false
        var outcomes: [String: String] = [:] // modelo -> motivo del último fallo (diagnóstico)
        var lastError: Error = GeminiError.connection("La IA no respondió")

        func callProgress() -> Double { min(0.8, 0.2 + 0.07 * Double(calls)) }

        // Cada modelo tiene su propia cuota: ante un 429 se prueba el SIGUIENTE al instante
        // (sin esperar). Solo se espera cuando todos los pendientes han dado 429 por minuto.
        var pending = candidates
        var pass = 0
        while !pending.isEmpty && calls < maxCalls && pass < 3 {
            pass += 1
            var retry: [String] = []
            var minWait: Double?
            for model in pending {
                if calls >= maxCalls { break }
                calls += 1
                report(callProgress(), pass == 1 ? "Generando con la IA…" : "Reintentando con la IA…")
                do {
                    let text = try attempt(model, prompt)
                    report(0.9, "Validando el menú…")
                    var why = "JSON ilegible"
                    if let json = parseJSON(text) {
                        if let slots = validateMenu(json, dishes: dishes, weekKey: weekKey, fixed: fixed, history: history) {
                            lastGoodModel = model
                            report(1.0, "¡Listo!")
                            return WeekMenu(weekKey: weekKey, slots: slots, createdAt: Engine.isoNow(), source: "ia")
                        }
                        why = lastValidationFailure
                        // Casi bueno: se repara en local solo lo que incumple y se acepta
                        if let fixedSlots = repairMenu(json, dishes: dishes, weekKey: weekKey, fixed: fixed, history: history) {
                            lastGoodModel = model
                            report(1.0, "¡Listo!")
                            return WeekMenu(weekKey: weekKey, slots: fixedSlots, createdAt: Engine.isoNow(), source: "ia")
                        }
                    }
                    lastError = GeminiError.invalidJSON(model)
                    outcomes[model] = "respuesta no válida (\(why))"
                    // Un solo reintento con el mismo modelo, diciéndole qué regla incumplió
                    if calls < maxCalls {
                        calls += 1
                        report(callProgress(), "Corrigiendo la respuesta de la IA…")
                        let fixPrompt = prompt + " AVISO: tu respuesta anterior incumplía esta regla: \(why). Genera de nuevo el menú completo respetando TODAS las reglas."
                        if let t2 = try? attempt(model, fixPrompt),
                           let j2 = parseJSON(t2),
                           let slots2 = validateMenu(j2, dishes: dishes, weekKey: weekKey, fixed: fixed, history: history) {
                            lastGoodModel = model
                            report(1.0, "¡Listo!")
                            return WeekMenu(weekKey: weekKey, slots: slots2, createdAt: Engine.isoNow(), source: "ia")
                        }
                    }
                } catch GeminiError.rateLimited(let m, let retryAfter, let daily) {
                    lastError = GeminiError.rateLimited(m, retryAfter, daily)
                    outcomes[model] = daily ? "cuota diaria" : "límite por minuto"
                    if daily {
                        sawDailyQuota = true
                        report(callProgress(), "Cuota diaria agotada en este modelo. Pruebo otro…")
                    } else {
                        sawMinuteQuota = true
                        // Como la webapp: un límite por minuto es de la clave, no del modelo; insistir solo lo agrava
                        _ = retryAfter
                        break
                    }
                } catch GeminiError.http(let code, _) where code == 404 {
                    lastError = GeminiError.http(code, model)
                    outcomes[model] = "no disponible (404)"
                    markDead(model)
                    _ = try? discoverModels(apiKey, refresh: true)
                } catch {
                    lastError = error
                    outcomes[model] = describe(error)
                }
            }
            guard !retry.isEmpty, calls < maxCalls else { break }
            var remaining = Int((minWait ?? 25).rounded(.up))
            while remaining > 0 {
                report(callProgress(), "Límite por minuto de Google. Reintento en \(remaining) s…")
                Thread.sleep(forTimeInterval: 1)
                remaining -= 1
            }
            pending = retry
        }
        if case GeminiError.rateLimited = lastError {
            let detail = candidates.compactMap { m in outcomes[m].map { "\(m): \($0)" } }.joined(separator: "; ")
            if sawDailyQuota && !sawMinuteQuota {
                throw GeminiError.connection("Error HTTP 429. Google ha agotado la cuota DIARIA de tu clave en todos los modelos probados (\(detail)); se renueva sobre las 09:00 (hora peninsular). La cuota es del proyecto de Google Cloud, no de la app.")
            }
            throw GeminiError.connection("Error HTTP 429. Google tiene limitada tu clave en todos los modelos probados (\(detail)). La cuota gratuita es del proyecto de Google Cloud de tu clave; prueba de nuevo en unos minutos.")
        }
        if !outcomes.isEmpty {
            let detail = candidates.compactMap { m in outcomes[m].map { "\(m): \($0)" } }.joined(separator: "; ")
            throw GeminiError.connection("La IA no devolvió un menú válido (\(detail)).")
        }
        throw lastError
    }

    static let ingredientBlocklist = try! NSRegularExpression(
        pattern: "^(aceite|sal|pimienta|vinagre|agua|azúcar|azucar|especias?|pimentón|pimenton|curry|orégano|oregano|comino|caldo|harina|ajo en polvo|perejil|laurel)\\b",
        options: .caseInsensitive)

    /// Z1
    static func cleanIngredients(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in raw {
            let n = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if n.isEmpty || n.count > 40 || seen.contains(n) { continue }
            if ingredientBlocklist.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil { continue }
            seen.insert(n)
            out.append(n)
        }
        return Array(out.prefix(12))
    }

    /// R0: ingredientes de un plato con IA
    static func generateIngredients(apiKey: String, dishName: String) throws -> [String] {
        let prompt = [
            "Plato: \"\(dishName)\".",
            "Piensa en una receta estándar y habitual de este plato (la versión tradicional más común en España) y devuelve los ingredientes principales que habría que comprar para hacerla (entre 3 y 12), en español, en minúsculas, con nombres de supermercado simples (por ejemplo \"pechuga de pollo\", \"tomate triturado\", \"champiñones\").",
            "Es mejor pasarse que quedarse corto: si dudas entre incluir un ingrediente o no, inclúyelo, también los secundarios y acompañamientos que lleva la receta (verduras, lácteos, huevos, pan rallado, etc.).",
            "No incluyas aceite, sal, pimienta, especias, hierbas, caldo, agua, azúcar, vinagre ni harina.",
            "Responde ÚNICAMENTE con JSON válido: {\"ingredientes\":[\"...\"]}",
        ].joined(separator: " ")
        let schema: [String: Any] = [
            "type": "OBJECT",
            "properties": ["ingredientes": ["type": "ARRAY", "items": ["type": "STRING"], "minItems": 3, "maxItems": 12]],
            "required": ["ingredientes"],
        ]
        var lastError: Error = GeminiError.connection("La IA no respondió")
        let models = try discoverModels(apiKey)
        let dead = deadModels()
        let cands = diversifiedCandidates(models: models.filter { !dead.contains($0) }, lastGood: lastGoodModel, limit: 6)
        var outcomes: [String] = []
        var lastError: Error = GeminiError.connection("La IA no respondió")
        for model in cands {
            do {
                let text = try callResilient(model: model, key: apiKey, prompt: prompt, schema: schema)
                if let json = parseJSON(text),
                   let raw = json["ingredientes"] as? [String] {
                    let cleaned = cleanIngredients(raw)
                    if !cleaned.isEmpty { lastGoodModel = model; return cleaned }
                }
                outcomes.append("\(model): respuesta vacía")
                lastError = GeminiError.invalidJSON(model)
            } catch GeminiError.rateLimited(let m, let r, let d) {
                lastError = GeminiError.rateLimited(m, r, d)
                break // límite de la clave: insistir con otros modelos solo lo agrava
            } catch GeminiError.http(let code, _) where code == 404 {
                markDead(model)
                outcomes.append("\(model): no disponible (404)")
                lastError = GeminiError.http(code, model)
            } catch {
                lastError = error
                outcomes.append("\(model): \(describe(error))")
            }
        }
        if case GeminiError.rateLimited = lastError { throw lastError }
        if !outcomes.isEmpty { throw GeminiError.connection("La IA no respondió (\(outcomes.joined(separator: "; ")))") }
        throw lastError
    }

    /// mgProbeDynamic: probar la clave
    static func testKey(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw GeminiError.noKey }
        var report = ["Prueba de Gemini · app nativa"]
        let models = try discoverModels(trimmed, refresh: true)
        report.append("models.list: OK. Modelos de texto con generateContent: " + models.joined(separator: ", "))
        let schema: [String: Any] = ["type": "OBJECT", "properties": ["ok": ["type": "BOOLEAN"]], "required": ["ok"]]
        for model in models.prefix(6) {
            do {
                let text = try call(model: model, key: trimmed, prompt: "Devuelve este JSON, sin más texto: {\"ok\":true}", schema: schema)
                if parseJSON(text)?["ok"] as? Bool == true {
                    report.append(model + ": OK. Clave comprobada; Gemini responde. La cuota puede cambiar después.")
                    modelCache = (trimmed, Date(), [model] + models.filter { $0 != model })
                    return report.joined(separator: "\n")
                }
                report.append(model + ": La respuesta no contiene la confirmación esperada.")
            } catch {
                report.append(model + ": " + error.localizedDescription)
            }
        }
        throw GeminiError.connection(report.joined(separator: "\n") + "\nNingún intento funcionó.")
    }
}

// MARK: - URLSession síncrona (la lógica de generación ya corre en background)

extension URLSession {
    func synchronousDataTask(with request: URLRequest) throws -> (Data, URLResponse) {
        var result: Result<(Data, URLResponse), Error>?
        let semaphore = DispatchSemaphore(value: 0)
        let task = dataTask(with: request) { data, response, error in
            if let data = data, let response = response {
                result = .success((data, response))
            } else {
                result = .failure(error ?? GeminiError.connection("No se pudo conectar con Gemini. Revisa la conexión o las restricciones de la clave."))
            }
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()
        return try result!.get()
    }
}
