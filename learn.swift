import Cocoa

// MARK: - Слова, выученные у пользователя
//
// Системный словарь не знает имён собственных, названий и жаргона — именно они и остаются
// непочиненными. Но каждая ручная перебивка это осознанное решение человека: он сказал,
// каким должно быть слово. Запоминаем — и дальше автомат справляется сам.

final class LearnedWords {
    static let shared = LearnedWords()

    /// язык -> слова в нижнем регистре
    ///
    /// Читают их из двух потоков: колбэк перехвата спрашивает на главном, догоняющая
    /// проверка — на очереди словаря. Словарь Swift этого не прощает, поэтому замок.
    private var words: [String: Set<String>] = [:]
    private let lock = NSLock()
    private let url: URL

    private var loadedStamp: Date?

    private init() {
        url = dataDirectory().appendingPathComponent("learned.json")
        load()
    }

    private func load() {
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([String: [String]].self, from: data) {
            words = stored.mapValues(Set.init)
        }
        loadedStamp = fileStamp(url)
    }

    /// Файл правили руками (в меню есть «Открыть…») — перечитываем. Своя запись отмечает
    /// метку сама, так что перечитываем только чужие изменения.
    func reloadIfChanged() {
        guard fileStamp(url) != loadedStamp else { return }
        lock.lock(); defer { lock.unlock() }
        load()
    }

    func contains(_ word: String, language: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return words[language]?.contains(word.lowercased()) ?? false
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return words.values.reduce(0) { $0 + $1.count }
    }

    func list(language: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return (words[language] ?? []).sorted()
    }

    /// Есть ли в тексте хоть одно выученное слово этого языка.
    func containsAny(_ text: String, language: String) -> Bool {
        wordsIn(text).contains { contains($0, language: language) }
    }

    /// Разбивает исправленный текст на слова и запоминает те, которых словарь не знает.
    /// `force` — запомнить даже то, что словарь и так считает словом: так урок перевешивает
    /// ветку опечаток, которая иначе перебила бы слово снова.
    func learn(_ text: String, language: String, force: Bool = false) {
        var added = false
        for word in wordsIn(text) where force || !isRealWord(word, language: language) {
            lock.lock()
            words[language, default: []].insert(word.lowercased())
            lock.unlock()
            added = true
            trace("выучил «\(word)» как \(language)")
        }
        if added { save() }
    }

    /// Пользователь перебил обратно — значит выучили зря, забываем.
    func forget(_ text: String, language: String) {
        var removed = false
        for word in wordsIn(text) where contains(word, language: language) {
            lock.lock()
            words[language]?.remove(word.lowercased())
            lock.unlock()
            removed = true
            trace("забыл «\(word)» из \(language)")
        }
        if removed { save() }
    }

    func removeAll() {
        lock.lock()
        words.removeAll()
        lock.unlock()
        save()
    }

    /// Только буквенные куски длиной от трёх: цифры, знаки и обрывки запоминать незачем.
    /// Порог тот же, с какого автомат вообще берётся за слово: учить то, что он потом
    /// не сможет применить, бессмысленно. Ниже двух букв не опускаемся — однобуквенные
    /// закрыты списком частотных, а урок из одной буквы слишком легко дать случайно.
    private func wordsIn(_ text: String) -> [String] {
        let minimum = max(2, Settings.shared.shortWordRule.minimumLength)
        // Слово с цифрой — не словарное: из «wh30» раньше выходило бессмысленное «wh».
        // Такие пары живут в личном словаре перебивок (ManualReplacements), не здесь.
        return text.split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= minimum && $0.allSatisfy(\.isLetter) }
    }

    private func save() {
        lock.lock()
        let plain = words.mapValues { Array($0).sorted() }
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(plain) else { return }
        try? data.write(to: url, options: .atomic)
        loadedStamp = fileStamp(url)
    }
}

/// Запоминает результат ручной перебивки: что получилось — верно, что было — ошибка.
/// Последняя ручная перебивка. По ней отличаем настоящую отмену от повторного нажатия.
private var lastManualFix: (before: String, after: String)?

/// Сколько раз человек отменял одну и ту же автоматическую починку. Хранится на диске:
/// отмены редки, и две из них вполне могут прийтись на разные запуски.
final class UndoTally {
    static let shared = UndoTally()
    private var counts: [String: Int]
    private let url = dataDirectory().appendingPathComponent("undo-tally.json")

    private init() {
        counts = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: url))) ?? [:]
    }

    /// Возвращает, который это раз.
    func bump(_ word: String, language: String) -> Int {
        let key = language + ":" + word.lowercased()
        counts[key, default: 0] += 1
        if let data = try? JSONEncoder().encode(counts) { try? data.write(to: url, options: .atomic) }
        return counts[key] ?? 1
    }
}

/// После скольких отмен одной и той же автопочинки слово считается выученным.
let undoLessonThreshold = 2

/// Личный словарь перебивок: что человек перебивал хоткеем сам, и сколько раз.
///
/// Системный словарь не судья тому, что с цифрой или из жаргона: «цр30» -> «wh30» автомат
/// не тронет никогда, потому что ни одна сторона не слово. А человек перебивает это каждый
/// день. После второго одинакового ручного перебива пара становится правилом: такое слово
/// автомат перебивает сам, не спрашивая словарь. Правило — это разрешение перебить (ответ
/// всё равно считается раскладкой), поэтому хранить достаточно само слово; результат лежит
/// рядом для глаз. Отмена правила хоткеем его стирает.
final class ManualReplacements {
    static let shared = ManualReplacements()

    /// Правила: язык набора -> (слово в нижнем регистре -> что печатать). Это и есть файл
    /// `replacements.json`, его можно править руками: {"ru": {"цр30": "wh30"}, "en": {}}.
    private var rules: [String: [String: String]] = [:]
    /// Счётчики ещё не ставших правилами перебивок — отдельно, чтобы не мешались под рукой.
    private var pending: [String: Int] = [:]
    private let lock = NSLock()
    private let url = dataDirectory().appendingPathComponent("replacements.json")
    private let pendingURL = dataDirectory().appendingPathComponent("replacements-pending.json")
    private var loadedStamp: Date?

    private init() { load() }

    private func load() {
        rules = [:]
        if let data = try? Data(contentsOf: url),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in raw {
                if let table = value as? [String: Any] {
                    // Новый формат: язык -> слово -> результат.
                    if let plain = value as? [String: String] {
                        rules[key] = Dictionary(uniqueKeysWithValues: plain.map { ($0.key.lowercased(), $0.value) })
                    } else if key.contains(":"), let to = table["to"] as? String {
                        // Старый плоский формат «ru:цр30» -> {to, count}: переносим.
                        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
                        let count = table["count"] as? Int ?? 0
                        if parts.count == 2, count >= replacementRuleThreshold {
                            rules[parts[0], default: [:]][parts[1].lowercased()] = to
                        } else if parts.count == 2 {
                            pending[key] = count
                        }
                    }
                }
            }
        }
        if let data = try? Data(contentsOf: pendingURL),
           let stored = try? JSONDecoder().decode([String: Int].self, from: data) {
            pending.merge(stored) { current, _ in current }
        }
        loadedStamp = fileStamp(url)
    }

    func reloadIfChanged() {
        guard fileStamp(url) != loadedStamp else { return }
        lock.lock(); defer { lock.unlock() }
        load()
    }

    /// Что печатать вместо слова, если на него есть правило.
    func replacement(for word: String, language: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return rules[language]?[word.lowercased()]
    }

    /// Возвращает, который это раз; на втором пара становится правилом.
    func record(typed: String, fixed: String, language: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let word = typed.lowercased()
        if rules[language]?[word] != nil { return replacementRuleThreshold }
        let key = language + ":" + word
        let count = (pending[key] ?? 0) + 1
        if count >= replacementRuleThreshold {
            pending.removeValue(forKey: key)
            rules[language, default: [:]][word] = fixed
        } else {
            pending[key] = count
        }
        save()
        return count
    }

    func forget(typed: String, language: String) {
        lock.lock(); defer { lock.unlock() }
        let word = typed.lowercased()
        let hadRule = rules[language]?.removeValue(forKey: word) != nil
        let hadPending = pending.removeValue(forKey: language + ":" + word) != nil
        if hadRule || hadPending { save() }
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return rules.values.reduce(0) { $0 + $1.count }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(rules) { try? data.write(to: url, options: .atomic) }
        if let data = try? encoder.encode(pending) { try? data.write(to: pendingURL, options: .atomic) }
        loadedStamp = fileStamp(url)
    }
}

/// Дата изменения файла — чтобы заметить правку руками.
func fileStamp(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

/// После скольких одинаковых ручных перебивок пара становится правилом.
let replacementRuleThreshold = 2

func learnFromManualFix(before: String, after: String, from: Layout, to: Layout) {
    guard let sourceLanguage = dictionaryLanguage(for: from),
          let targetLanguage = dictionaryLanguage(for: to) else { return }

    // Отмена — это возврат ровно того, что мы только что починили: «Ощкф» -> «Jora» -> «Ощкф».
    // Раньше отменой считалась любая перебивка слова, которое когда-то выучили. Стоило нажать
    // хоткей второй раз — посмотреть результат, промахнуться мимо нужного слова — и урок
    // стирался. Отсюда и брались слова, которые приходится переключать руками снова и снова.
    if let last = lastManualFix, last.after == before, last.before == after {
        LearnedWords.shared.forget(before, language: sourceLanguage)
        lastManualFix = nil
        return
    }

    // Отмена автоматической починки: «шт» -> «in» -> хоткеем обратно в «шт». Один раз —
    // случайность или разовое решение, и словарь трогать нельзя. Но второй раз на том же
    // слове — это уже настойчивость: человек говорит, что «шт» слово, а «in» здесь не к
    // месту. Запоминаем слово за языком набора, и автомат его больше не перебивает.
    if isUndoOfAutoFix(before: before, after: after) {
        let times = UndoTally.shared.bump(after, language: targetLanguage)
        trace("отмена автопочинки «\(before)» -> «\(after)», раз: \(times)")
        if times >= undoLessonThreshold {
            LearnedWords.shared.learn(after, language: targetLanguage, force: true)
        }
        // Если автомат перебил по личному правилу, а человек вернул — правило отменено.
        ManualReplacements.shared.forget(typed: after, language: targetLanguage)
        lastManualFix = (before, after)
        return
    }

    // Личный словарь перебивок: одно слово, перебитое хоткеем. Второй раз на том же слове
    // делает его правилом — дальше автомат перебивает сам. Длинные выделения и строки с
    // пробелами сюда не идут: правило — про слово, а не про фразу.
    if !before.contains(where: \.isWhitespace), before.count <= 40 {
        let times = ManualReplacements.shared.record(typed: before, fixed: after, language: sourceLanguage)
        trace("личный словарь: «\(before)» -> «\(after)», раз: \(times)")
    }

    // Перебили нормальное слово в бессмыслицу — это разовое решение, а не урок. Выучив
    // «ghbdtn» как английское слово, автомат больше никогда не починил бы его в «привет».
    if isRealWord(before, language: sourceLanguage),
       !isRealWord(after, language: targetLanguage) {
        lastManualFix = (before, after)
        return
    }

    LearnedWords.shared.learn(after, language: targetLanguage)
    // Абракадабру, которую починили, из словаря убираем: если она туда когда-то попала,
    // автомат считал её настоящим словом и обходил стороной.
    LearnedWords.shared.forget(before, language: sourceLanguage)
    lastManualFix = (before, after)
}
