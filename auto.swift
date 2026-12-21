import Cocoa
import Carbon

// MARK: - Автоматический режим
//
// Перехватываем набор, копим текущее слово и на разделителе решаем, не абракадабра ли это.
// Разделитель придерживаем: сначала правка, потом уже он — так в тексте не мелькает мусор.
// Критерий: слово не проходит проверку в языке своей раскладки, а после перебивки
// проходит в языке другой. Словари берём системные — те же, что подчёркивают в TextEdit.

private var autoLayouts: [Layout] = []
var buffer = ""
private var lastFix: (typed: String, fixed: String)?

/// Отмена автоматической починки: хоткей вернул ровно то, что автомат только что заменил.
func isUndoOfAutoFix(before: String, after: String) -> Bool {
    guard let last = lastFix else { return false }
    return last.fixed.lowercased() == before.lowercased()
        && last.typed.lowercased() == after.lowercased()
}

/// Последнее законченное слово и разделитель, которым его закончили, — ровно то, что сейчас
/// стоит на экране слева от курсора.
///
/// Нужно хоткею. Пока слово набирается, оно живёт в буфере, и ⌥/ перебивает его оттуда. Но
/// стоит нажать пробел — буфер пуст, и хоткею нечего перебивать: он лишь дёргал раскладку.
/// А это ровно тот момент, когда ⌥/ нужнее всего, потому что автоматическая починка
/// срабатывает именно на разделителе, и отменять её хочется сразу же.
private var lastCompleted: (text: String, separator: Character)?

func lastCompletedWord() -> (text: String, separator: Character)? { lastCompleted }
func setLastCompleted(_ value: (text: String, separator: Character)?) { lastCompleted = value }

/// Номер «поколения» ввода. Растёт всякий раз, когда набранное слово перестаёт быть нашим:
/// Enter, стрелки, щелчок мышью, аккорд с ⌘, снятый системой тап.
///
/// Нужен догоняющей правке. Она приходит на десятки миллисекунд позже разделителя, и за это
/// время человек успевает нажать Enter — сообщение уже отправлено, а наши ⌫ прилетают в
/// пустое поле и стирают что попало. Правка сверяет поколение и молча отменяется, если оно
/// сменилось. Обещание «по Enter починки нет» держится именно здесь.
private var inputEpoch = 0

/// Буфер начат не с начала слова: пока система держала тап снятым, часть букв прошла мимо нас.
/// На экране слово целое, у нас — огрызок, и судить по нему нельзя. Самый дорогой случай —
/// хвост сокращения: «We've» теряет голову, в буфере остаётся «'ve», в кириллице это «эму»,
/// настоящее русское слово, и строка превращается в «Weэму».
private var wordHeadUnknown = false

private func invalidateWord() {
    buffer = ""
    lastCompleted = nil     // курсор уехал: слева от него уже не то слово
    wordHeadUnknown = false
    inputEpoch &+= 1
}


/// Клавиши, после которых текущее слово теряет смысл: стрелки, Enter, Tab, Esc.
private let resetKeys: Set<Int64> = [123, 124, 125, 126, 36, 76, 48, 53, 115, 116, 119, 121]

/// Символ считается частью слова, если он буква хотя бы в одной из раскладок.
/// Это не педантизм: «.» на русской клавиатуре — это «ю», а «[» — «х». Обрывая слово
/// на них, мы бы не починили ни «свою», ни «люблю», ни «объём».
func isWordCharacter(_ character: Character, layouts: [Layout]) -> Bool {
    if character.isLetter { return true }
    // Цифра одинакова в любой раскладке, но слово она не заканчивает: «info@1door.cc»,
    // «michaelb2», «wh30». Раньше она была ни буквой, ни разделителем — и перехват на ней
    // молча обнулял слово, так что адрес с цифрой распадался на две половины, и ни одна не
    // была похожа на адрес. Словарь слово с цифрой всё равно не судит; его чинит только
    // правило адреса, а остальное — хоткей.
    if character.isNumber { return true }
    for source in layouts {
        guard let key = source.charToKey[character] else { continue }
        for target in layouts where target.id != source.id {
            let twin = target.keyToChar[Layout.Key(code: key.code, shift: key.shift)]
            if twin?.isLetter == true { return true }
        }
    }
    return false
}

func dictionaryLanguage(for layout: Layout) -> String? {
    guard let raw = layout.languages.first else { return nil }
    let code = String(raw.prefix(2))
    return NSSpellChecker.shared.availableLanguages.contains(code) ? code : nil
}

/// Строгая проверка по системному словарю.
///
/// Важно: на строке с пунктуацией внутри ("k.,k.") NSSpellChecker не находит слов
/// и рапортует «ошибок нет». Принять это за успех — значит однажды подменить
/// нормальный текст мусором, поэтому такие строки словом не считаем вовсе.
private var spellCache: [String: Bool] = [:]

/// Очередь словаря и замки к общим таблицам.
///
/// Догоняющая проверка когда-то ушла из колбэка на главный поток — и упёрлась в то же самое:
/// колбэк перехвата живёт на главном цикле. Один вызов `NSSpellChecker.guesses` стоит около
/// 5 мс, первый — десятки; пока главный поток ищет подсказки к одному слову, следующие
/// клавиши ждут своей очереди. Задержка тапа дорастает до полусотни миллисекунд (у соседних
/// перехватчиков — доли), система вправе его снять, и мимо проходит целый кусок фразы.
///
/// Поэтому словарь работает на своей очереди, а главный поток занят только печатью. Очередь
/// последовательная: NSSpellChecker один на процесс, дёргать его из двух потоков разом
/// незачем. Замков два, и это не перестраховка: у словаря свой, у кешей свой — колбэк читает
/// кеш и не должен ждать, пока в словаре ищется чужое слово.
let dictionaryQueue = DispatchQueue(label: "switcher.dictionary", qos: .userInitiated)
private let spellLock = NSLock()
private let cacheLock = NSLock()

/// Ответ словаря, если он известен без обращения к системе: nil — «не спрашивали».
///
/// Разделение не косметическое. Первый запрос про незнакомое слово читает словарь с диска и
/// занимает десятки миллисекунд, а колбэк перехвата обязан возвращаться мгновенно: пока он
/// думает, система вправе снять тап, и все клавиши этого окна теряются вместе с ним —
/// снаружи это выглядит как «целый кусок фразы не перебился, а через минуту всё снова
/// работает». Поэтому в колбэке спрашиваем только кеш, а промах уводим на главный поток.
func cachedRealWord(_ word: String, language: String) -> Bool? {
    guard !word.isEmpty, word.allSatisfy({ $0.isLetter }) else { return false }
    // Выученное у пользователя весомее словаря: это его собственное решение.
    if LearnedWords.shared.contains(word, language: language) { return true }
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return spellCache[language + ":" + word]
}

/// Прописная буква не в начале слова: «УчЖ», «QwX», «СССР». Словарь такие строки считает
/// сокращениями и подтверждает любую.
private func looksLikeAbbreviation(_ word: String) -> Bool {
    word.dropFirst().contains { $0.isUppercase }
}

private func spellCheck(_ word: String, language: String) -> Bool {
    spellLock.lock()
    defer { spellLock.unlock() }
    return NSSpellChecker.shared.checkSpelling(
        of: word, startingAt: 0, language: language,
        wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
}

func isRealWord(_ word: String, language: String) -> Bool {
    if let known = cachedRealWord(word, language: language) { return known }
    var result = spellCheck(word, language: language)
    // Дыра размером с «Ex:». Двоеточие на русской раскладке — это «Ж», перебивка даёт «УчЖ»,
    // словарь отвечает «настоящее русское слово» (хотя «учж» не знает), и набранный
    // по-английски текст уверенно уезжает в кириллицу. Поэтому у строки с необычным
    // регистром спрашиваем ещё и нижний: настоящее слово его переживает, сокращение — нет.
    if result, looksLikeAbbreviation(word) {
        result = spellCheck(word.lowercased(), language: language)
    }
    cacheLock.lock()
    if spellCache.count > 5000 { spellCache.removeAll() }
    spellCache[language + ":" + word] = result
    cacheLock.unlock()
    return result
}

/// Английские сокращения: «I've», «don't», «it's», «isn't».
///
/// Спрашивать словарь про строку с апострофом нельзя — на пунктуации NSSpellChecker слов не
/// находит и рапортует «ошибок нет», то есть подтверждает любую кашу. Поэтому апостроф
/// разбираем сами: справа должен стоять один из хвостов, которых в английском ровно горстка,
/// слева — настоящее слово, и вот его уже можно спросить у словаря, потому что оно из букв.
private let contractionTails: Set<String> = ["s", "t", "ve", "re", "ll", "d", "m"]

/// Основа сокращения — то, что надо проверить по словарю. Их две только у «n't»: в «can't»
/// словом оказывается «can», а в «isn't» — «is», и заранее не угадать, чей это случай.
private func contractionStems(_ word: String, language: String) -> [String] {
    guard language == "en" else { return [] }
    let parts = word.replacingOccurrences(of: "\u{2019}", with: "'")
        .split(separator: "'", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return [] }
    let stem = String(parts[0])
    let tail = String(parts[1]).lowercased()
    guard !stem.isEmpty, contractionTails.contains(tail),
          stem.allSatisfy({ $0.isLetter }) else { return [] }
    guard tail == "t", stem.lowercased().hasSuffix("n") else { return [stem] }
    return [stem, String(stem.dropLast())]
}

/// Настоящее ли это слово — с апострофом или без. nil означает «ответ есть только у словаря,
/// а спрашивать его сейчас нельзя» (см. cachedRealWord).
private func knownWord(_ word: String, language: String, allowLookup: Bool) -> Bool? {
    var candidates = [word]
    if !word.allSatisfy({ $0.isLetter }) {
        candidates = contractionStems(word, language: language)
        if candidates.isEmpty { return false }
    }
    var sawUnknown = false
    for candidate in candidates {
        if let known = cachedRealWord(candidate, language: language) {
            if known { return true }
        } else if allowLookup {
            if isRealWord(candidate, language: language) { return true }
        } else {
            sawUnknown = true
        }
    }
    return sawUnknown ? nil : false
}

/// Дамерау—Левенштейн: перестановка соседних букв стоит одну ошибку, а не две. Именно так
/// выглядит промах по клавише — «переключил» превращается в «прееключил».
private func editDistance(_ a: [Character], _ b: [Character]) -> Int {
    guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
    var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 0...a.count { d[i][0] = i }
    for j in 0...b.count { d[0][j] = j }
    for i in 1...a.count {
        for j in 1...b.count {
            let cost = a[i - 1] == b[j - 1] ? 0 : 1
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
            }
        }
    }
    return d[a.count][b.count]
}

/// Слово с опечаткой: после перебивки получается не словарное слово, а почти словарное.
///
/// Опечатка — не редкость, а норма набора, и ровно на ней автомат замолкал: «ghttrk.xbk»
/// даёт «прееключил» (буквы переставлены), словарь такого не знает, и строка оставалась
/// латиницей целиком, посреди уже починенной фразы. Поэтому спрашиваем у словаря подсказки:
/// если среди них есть слово в одной ошибке от нашего, человек писал на этом языке — и мы
/// переводим строку как есть. Саму опечатку не трогаем, это не наше дело: подчеркнуть её
/// умеет и текстовое поле.
///
/// Порог в пять букв — не украшение. На коротких строках подсказки находятся почти всегда
/// («тзь» → «язь», «фыв» → «фев»), и без порога `npm` с `asdf` уехали бы в кириллицу.
/// На полусотне типовых латинских слов (npm, kubectl, github, webpack, vercel…) правило
/// срабатывает один раз, и то на имени собственном — потому подсказки с прописной буквы
/// для слова со строчной не в счёт.
private let looseMinimumLength = 5
private var looseCache: [String: Bool] = [:]

private func computeNearRealWord(_ word: String, language: String) -> Bool {
    let range = NSRange(location: 0, length: (word as NSString).length)
    spellLock.lock()
    let guesses = NSSpellChecker.shared.guesses(forWordRange: range, in: word, language: language,
                                                inSpellDocumentWithTag: 0) ?? []
    spellLock.unlock()
    let typed = Array(word.lowercased())
    let startsLower = word.first?.isLowercase == true
    for guess in guesses.prefix(8) {
        if startsLower, guess.first?.isUppercase == true { continue }   // имя собственное
        if editDistance(typed, Array(guess.lowercased())) <= 1 { return true }
    }
    return false
}

/// nil — «ответ есть только у словаря, а спрашивать его сейчас нельзя» (см. cachedRealWord).
private func nearRealWord(_ word: String, language: String, allowLookup: Bool) -> Bool? {
    guard word.count >= looseMinimumLength, word.allSatisfy({ $0.isLetter }),
          !looksLikeAbbreviation(word) else { return false }
    let key = language + ":" + word
    cacheLock.lock()
    let cached = looseCache[key]
    cacheLock.unlock()
    if let known = cached { return known }
    guard allowLookup else { return nil }
    let result = computeNearRealWord(word, language: language)
    cacheLock.lock()
    if looseCache.count > 5000 { looseCache.removeAll() }
    looseCache[key] = result
    cacheLock.unlock()
    return result
}

/// Первый запрос к словарю грузит его с диска и может занять десятки миллисекунд.
/// В колбэке перехвата такая пауза стоит отключения тапа системой, поэтому греем заранее.
func warmUpDictionaries(_ layouts: [Layout]) {
    for layout in layouts {
        guard let language = dictionaryLanguage(for: layout) else { continue }
        _ = isRealWord(language == "ru" ? "тест" : "test", language: language)
    }
}

/// Почта, домен или ссылка: словарь про них ничего не знает, но структура говорит сама за себя.
func looksLikeAddress(_ text: String) -> Bool {
    let patterns = [
        "^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$",          // почта
        "^(https?://|www\\.)[A-Za-z0-9./?&=_%+-]+$",                  // ссылка
        "^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)*\\.(com|ru|org|net|io|dev|app|me|cc|au|uk|us|co|ai)$", // домен
    ]
    return patterns.contains { pattern in
        text.range(of: pattern, options: .regularExpression) != nil
    }
}

/// Словарь исключений для слов в один-два символа.
///
/// Системный словарь на такой длине не судья ни с одной стороны. Он одинаково «узнаёт»
/// и «не», и «фу», и «иг», и «дн», а заодно считает английским словом «bp» — из-за чего
/// «из» не чинилось никогда: проверка «слово нормально читается как есть» срабатывала
/// раньше всех остальных. Поэтому короткие слова со словарём вообще не сверяются, только
/// с этими списками, и решение читается в одну строку: набранное — слово своего языка
/// (не трогаем), перебитое — слово чужого (чиним). Одновременно в обоих списках короткое
/// слово не встречается, в этом вся идея.
let shortWordExceptions: [String: Set<String>] = [
    "ru": ["а", "в", "и", "к", "о", "с", "у", "я",
           "аж", "ах", "бы", "во", "вы", "да", "до", "ее", "её", "ей", "ею", "же", "за",
           "из", "им", "их", "ко", "ли", "мы", "на", "не", "ни", "но", "ну", "об", "он",
           "от", "ох", "по", "со", "та", "те", "то", "ту", "ты", "уж", "ум", "эй", "эх"],
    "en": ["a", "i",
           "ad", "ah", "am", "an", "as", "at", "ax", "be", "by", "do", "ex", "go", "he",
           "hi", "id", "if", "in", "is", "it", "la", "lo", "me", "my", "no", "of", "oh",
           "ok", "on", "or", "ox", "pi", "pm", "re", "so", "ta", "to", "um", "up", "us",
           "we"],
]

/// Приговор слову. Третий случай — не лень, а следствие устройства перехвата: ответ знает
/// только системный словарь, а спрашивать его в колбэке тапа нельзя (см. cachedRealWord).
enum Verdict {
    case fix(String, Layout)
    case leave
    case unknown
}

/// Короткие слова: решение целиком по спискам исключений, без словаря.
///
/// Буквенность проверяем отдельно и с обеих сторон. «,» на русской раскладке — это «б»,
/// то есть формально часть слова; без этой проверки одинокая запятая перед пробелом
/// превратилась бы в букву.
private func shortWordVerdict(word: String, fixed: String,
                              source: String, target: String, to: Layout) -> (Verdict, String?) {
    guard word.allSatisfy({ $0.isLetter }), fixed.allSatisfy({ $0.isLetter }) else { return (.leave, nil) }

    // Выученное идёт первым: это решение человека, а не наша догадка, и оно весомее любого
    // правила ниже. Иначе урок «ФШ -> AI» не применился бы никогда — запрет на аббревиатуры
    // отвечал бы раньше, чем мы вспомним, что этому нас уже научили.
    if LearnedWords.shared.contains(word, language: source) { return (.leave, "выучено как слово языка набора") }
    if LearnedWords.shared.contains(fixed, language: target) { return (.fix(fixed, to), nil) }

    // «TT» -> «ЕЕ»: в списке исключений живут служебные слова, и пишут их строчными. Строка
    // с прописной не в начале — это аббревиатура (TT, AI, UX, PR), и ею список не распоряжается.
    guard !looksLikeAbbreviation(word), !looksLikeAbbreviation(fixed) else { return (.leave, "похоже на аббревиатуру") }
    if shortWordExceptions[source]?.contains(word.lowercased()) == true { return (.leave, "короткое слово языка набора из списка") }
    if shortWordExceptions[target]?.contains(fixed.lowercased()) == true { return (.fix(fixed, to), nil) }
    return (.leave, "короткого слова нет в списках")
}

/// Решает, надо ли чинить слово, и если да — возвращает исправленный вариант и целевую раскладку.
///
/// `allowLookup: false` — режим колбэка тапа: отвечаем только тем, что уже в кеше словаря,
/// а на промахе честно говорим `.unknown`, чтобы спросили снаружи.
/// Приговор с объяснением отказа — для журнала решений. `reason == nil` у отказа значит
/// «неинтересно»: слово языка набора, чья перебивка — не слово. Это обычный набор.
struct Explained {
    let verdict: Verdict
    let fixed: String?
    let reason: String?
}

func evaluate(word: String, layouts: [Layout], allowLookup: Bool = true) -> Verdict {
    evaluateExplained(word: word, layouts: layouts, allowLookup: allowLookup).verdict
}

func evaluateExplained(word: String, layouts: [Layout], allowLookup: Bool = true) -> Explained {
    func leave(_ fixed: String?, _ reason: String?) -> Explained { Explained(verdict: .leave, fixed: fixed, reason: reason) }
    func fix(_ fixed: String, _ to: Layout) -> Explained { Explained(verdict: .fix(fixed, to), fixed: fixed, reason: nil) }
    func unknown(_ fixed: String) -> Explained { Explained(verdict: .unknown, fixed: fixed, reason: nil) }

    guard word.count >= Settings.shared.shortWordRule.minimumLength,
          word.allSatisfy({ isWordCharacter($0, layouts: layouts) }) else { return leave(nil, nil) }
    // Слово, начатое апострофом, — это хвост сокращения, а голова («we», «you», «does») уже
    // стоит на экране и в буфер не попала. Судить по хвосту нельзя: «'ve» в кириллице читается
    // как «эму» — настоящее русское слово, — и «We've» на глазах превращается в «Weэму».
    //
    // Но не любой апостроф: русское слово на «э», набранное латиницей, тоже начинается с «'»
    // («'aatrn» — «эффект», «'nj» — «это»). Защита — только когда дальше идёт хвост
    // сокращения; остальное судим как обычно.
    if word.first == "'" || word.first == "\u{2019}",
       contractionTails.contains(String(word.dropFirst()).lowercased()) {
        return leave(nil, "хвост сокращения после апострофа")
    }
    guard let (from, to) = guessDirection(word, layouts: layouts),
          let sourceLanguage = dictionaryLanguage(for: from),
          let targetLanguage = dictionaryLanguage(for: to),
          sourceLanguage != targetLanguage else { return leave(nil, nil) }

    let fixed = convert(word, from: from, to: to)

    // Личный словарь перебивок: это слово человек уже дважды перебивал хоткеем сам
    // («цр30» -> «wh30»). Словарь тут не судья, и спрашивать его незачем. Если правило
    // вписано рукой и его результат — не раскладочная перебивка, печатаем его как есть.
    if let rule = ManualReplacements.shared.replacement(for: word, language: sourceLanguage) {
        return fix(rule.lowercased() == fixed.lowercased() ? fixed : rule, to)
    }

    // Один-два символа — свой мир, со словарём не разговариваем вовсе.
    if word.count < 3 {
        let (verdict, reason) = shortWordVerdict(word: word, fixed: fixed,
                                                 source: sourceLanguage, target: targetLanguage, to: to)
        return Explained(verdict: verdict, fixed: fixed, reason: reason)
    }

    // Слово нормально читается как есть — не лезем. В журнал это попадает, только если и
    // перебивка — слово: там автомат выбирал между двумя чтениями.
    switch knownWord(word, language: sourceLanguage, allowLookup: allowLookup) {
    case .some(true):
        let ambiguous = knownWord(fixed, language: targetLanguage, allowLookup: allowLookup) == .some(true)
        return leave(fixed, ambiguous ? "обе стороны — слова, оставил язык набора" : nil)
    case .none: return unknown(fixed)
    case .some(false): break
    }

    // «done.» — это «done» и точка, а не одно слово. Точка и запятая входят в слово, потому
    // что на русской раскладке это «ю» и «б», но словарю строку с ними не показать: со знаком
    // он её не знает, и верный английский уезжал в кириллицу («done.» -> «вщтую») — ветка
    // опечаток находила к «вщтую» подсказку. Поэтому отдельно спрашиваем про буквенную
    // сердцевину: если она настоящее слово языка набора, человек писал на нём.
    let core = String(word.drop(while: { !$0.isLetter }).reversed().drop(while: { !$0.isLetter }).reversed())
    if core != word, !core.isEmpty {
        switch knownWord(core, language: sourceLanguage, allowLookup: allowLookup) {
        case .some(true): return leave(fixed, "сердцевина «\(core)» — слово языка набора")
        case .none: return unknown(fixed)
        case .some(false): break
        }
    }

    // Обычный случай: результат — настоящее слово другого языка.
    switch knownWord(fixed, language: targetLanguage, allowLookup: allowLookup) {
    case .some(true): return fix(fixed, to)
    case .none: return unknown(fixed)
    case .some(false): break
    }

    // Слово с опечаткой: словарного совпадения нет, но есть подсказка в одной ошибке.
    switch nearRealWord(fixed, language: targetLanguage, allowLookup: allowLookup) {
    case .some(true):
        // Ровно один случай, когда это ошибка: опечатка в языке набора. «recieve» — кривой
        // английский, а не русский текст, и уезжать в кириллицу он не должен.
        switch nearRealWord(word, language: sourceLanguage, allowLookup: allowLookup) {
        case .some(true): return leave(fixed, "похоже на опечатку в языке набора")
        case .none: return unknown(fixed)
        case .some(false): return fix(fixed, to)
        }
    case .none: return unknown(fixed)
    case .some(false): break
    }

    // Особый случай: почта, домен, ссылка. Словарём их не проверить, зато структура
    // однозначна — случайный русский текст в валидный адрес не превращается.
    if looksLikeAddress(fixed), !looksLikeAddress(word) { return fix(fixed, to) }

    return leave(fixed, "перебивка — не словарное слово")
}

/// Отказ в журнал решений — если у него есть причина, достойная записи.
func noteRefusal(_ word: String, _ explained: Explained) {
    guard let reason = explained.reason else { return }
    let shown = explained.fixed.map { " (→ «\($0)»)" } ?? ""
    DecisionLog.note("отказ «\(word)»\(shown): \(reason)")
}

/// Стирает набранное слово и печатает исправленное вместе с разделителем.
/// Разделитель мы перехватили и до экрана не пустили, поэтому стираем ровно слово.
private func ms(_ from: Date, _ to: Date) -> Int { Int(to.timeIntervalSince(from) * 1000) }

/// - `separator`: символ, завершивший слово, — его допечатываем сами. `nil` для Enter:
///   он не символ, и возвращается отдельным нажатием уже после правки.
/// - `alreadyOnScreen`: слово успело уехать на экран вместе со всем, что человек набрал
///   следом. Тогда стирать надо и это тоже.
/// `followUpKey` — нажатие, которое надо вернуть после правки: Enter, который мы придержали.
/// Отдаём его той же очереди, иначе оно уедет раньше самой правки.
private func applyFix(word: String, separator: Character?, fixed: String, to layout: Layout,
                      alreadyOnScreen: Bool = false,
                      followUpKey: (code: CGKeyCode, flags: CGEventFlags)? = nil) {
    let started = Date()
    defer { trace("правка «\(word)» заняла \(Int(Date().timeIntervalSince(started) * 1000)) мс") }
    // Догоняющая правка: разделитель до экрана уже доехал, да и человек мог успеть начать
    // следующее слово. Стираем всё это и печатаем заново — иначе правка встанет посреди
    // набранного. При обычной правке стирать нечего: разделитель мы придержали.
    let pending = alreadyOnScreen ? buffer : ""
    let separatorOnScreen = alreadyOnScreen && separator != nil
    let erase = word.count + (separatorOnScreen ? 1 : 0) + pending.count
    let echo = fixed + (separator.map(String.init) ?? "") + pending
    expectEcho(backspaces: erase, text: echo)
    // Слово завершено разделителем — новое начинается с чистого листа. Чистим сразу:
    // отложенная чистка стирала бы первые буквы следующего слова. Набранное следом
    // возвращаем как есть, поэтому буфер догоняющей правки переживает её нетронутым.
    if !alreadyOnScreen { buffer = "" }
    replaceTyped(backspaces: erase, text: echo, tailKey: followUpKey) {
        armEchoDeadline()
        // Раскладку двигаем только на словах от трёх букв. «фе» -> «at» — слишком слабый
        // повод увести всю клавиатуру на английский: человек пишет русскую фразу, а
        // следующие слова после такого переезда выходят латиницей, и чинить приходится уже их.
        if word.count >= 3 { switchInputSource(to: layout) }
        trace("правка «\(word)» дошла за \(ms(started, Date())) мс")
    }
    lastFix = (word, fixed)
    // Разделителя на экране нет только в случае Enter — там и перебивать потом нечего.
    lastCompleted = separator.map { (fixed, $0) }
    announce(before: word, after: fixed, auto: true)
}

/// Возвращает true, если событие надо проглотить (мы введём его сами, уже после правки).
private var seenKeys = 0

// MARK: - Эхо собственной печати
//
// Свои backspace и символы возвращаются в тап и без метки: она переживает прогон не всегда.
// Раньше на это отвечали глухим таймаутом — 120 мс не копить вообще ничего. Ценой был
// пропуск начала следующего слова: пауза между разделителем и первой буквой у беглого
// набора как раз около сотни миллисекунд, так что «yfit» доезжало до проверки как «fit»,
// а это настоящее английское слово — и починка молча не срабатывала.
//
// Поэтому гасим не время, а ровно то, что напечатали сами: список ожидаемых событий в том
// порядке, в каком мы их отправили. Совпало с началом списка — наше, вычёркиваем; не
// совпало — ввод пользователя, копим как обычно.

private enum Echo {
    case key(CGKeyCode)      // наш backspace
    case char(Character)     // наш напечатанный символ
}

private var expectedEcho: [Echo] = []
private var echoDeadline = Date.distantPast

/// Объявляет, что мы сейчас напечатаем. Вызывать до отправки событий.
func expectEcho(backspaces: Int, text: String) {
    expectedEcho = Array(repeating: Echo.key(keyBackspace), count: backspaces) + text.map { Echo.char($0) }
    // Пока события не отправлены, ожиданию истекать не с чего: отсчёт начнётся в armEchoDeadline().
    // Отсчитывать отсюда — та же ошибка, что и раньше: срок истекал ещё до того, как эхо
    // возвращалось, все наши символы принимались за ввод пользователя и оседали в буфере.
    echoDeadline = .distantFuture
}

/// Запускает отсчёт: всё отправлено, дальше эхо либо придёт, либо мы перестанем его ждать.
/// Страховка нужна, иначе список однажды съест настоящий ⌫ пользователя.
///
/// Отсчёт заводим не здесь, а когда главный поток вернётся в run loop. Иначе любая долгая
/// работа сразу после отправки съедает срок целиком — ровно так и вышло со звуком починки.
func armEchoDeadline() {
    guard !expectedEcho.isEmpty else { return }
    DispatchQueue.main.async {
        guard !expectedEcho.isEmpty else { return }
        echoDeadline = Date().addingTimeInterval(0.6)
    }
}

/// true — событие наше собственное; в буфер оно не идёт, до приложения доходит как обычно.
private func consumeEcho(_ event: CGEvent) -> Bool {
    guard let head = expectedEcho.first else { return false }
    guard Date() <= echoDeadline else {
        trace("эхо: не дождался \(expectedEcho.count) событий — сбрасываю ожидание")
        expectedEcho.removeAll()
        return false
    }

    switch head {
    case .key(let expected):
        guard CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == expected else { return false }
    case .char(let expected):
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length,
                                       unicodeString: &chars)
        guard length >= 1, let scalar = Unicode.Scalar(chars[0]),
              Character(scalar) == expected else { return false }
    }
    expectedEcho.removeFirst()
    return true
}

/// Последнее набранное слово — им пользуется и ручной хоткей: копировать выделение через
/// ⌘C во многих приложениях (браузеры, Electron) не выходит, а следить за клавиатурой — всегда.
func currentTypedWord() -> String { buffer }
func setTypedBuffer(_ text: String) { buffer = text }

private func handleKeyDown(_ event: CGEvent) -> Bool {
    // Фокус в поле пароля: система включает Secure Input. Ничего не копим и не помним.
    if IsSecureEventInputEnabled() {
        invalidateWord()
        return false
    }
    // Наша собственная печать (метку потеряла по дороге) — мимо буфера, но в приложение.
    if consumeEcho(event) { return false }

    let flags = event.flags
    // Клавиши с ⌥ (в т.ч. сам хоткей ⌥/) — не набор текста. Буфер НЕ трогаем: он нужен хоткею.
    if flags.contains(.maskAlternate) { return false }
    // Любой аккорд с ⌘/⌃ — это команда, а не набор текста.
    if flags.contains(.maskCommand) || flags.contains(.maskControl) {
        invalidateWord()
        return false
    }

    let code = event.getIntegerValueField(.keyboardEventKeycode)
    if code == Int64(keyReturn) || code == Int64(keyNumpadReturn) {
        return handleReturn(code: CGKeyCode(code), flags: flags)
    }
    if resetKeys.contains(code) { invalidateWord(); return false }
    if code == Int64(keyBackspace) {
        if !buffer.isEmpty { buffer.removeLast() }
        return false
    }

    var length = 0
    var chars = [UniChar](repeating: 0, count: 8)
    event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length,
                                   unicodeString: &chars)
    guard length >= 1, let scalar = Unicode.Scalar(chars[0]) else { return false }
    let character = Character(scalar)

    // Слово копим всегда — даже с выключенным автоматом, ради ручного хоткея.
    if isWordCharacter(character, layouts: activeLayouts(from: autoLayouts)) {
        if !expectedEcho.isEmpty {
            trace("ввод «\(character)» пришёл посреди нашей печати (ждём ещё \(expectedEcho.count))")
        }
        buffer.append(character)
        if buffer.count > 40 { buffer.removeFirst() }   // страховка от разрастания
        return false
    }

    // Разделитель — слово закончено.
    let word = buffer
    buffer = ""
    guard character.isWhitespace || character.isPunctuation || character.isSymbol
    else { return false }
    // Слово закончилось — следующее начнётся при нас, с первой буквы.
    let headUnknown = wordHeadUnknown
    wordHeadUnknown = false
    // Автоматически чиним только если автомат включён; следить за словом — всё равно следим.
    guard Settings.shared.autoEnabled else { return false }
    guard !word.isEmpty else { return false }
    guard !headUnknown else {
        trace("авто: «\(word)» — начало слова прошло мимо снятого тапа, не трогаю")
        DecisionLog.note("пропуск «\(word)»: начало слова прошло мимо снятого тапа")
        return false
    }
    let layouts = activeLayouts(from: autoLayouts)
    // Слева от курсора теперь стоит это слово с этим разделителем. Если починка сработает,
    // applyFix перепишет запись на починенный вариант — хоткею нужно то, что на экране.
    lastCompleted = (word, character)
    // В колбэке спрашиваем только кеш: обращение к системному словарю здесь стоит тапа.
    let explained = evaluateExplained(word: word, layouts: layouts, allowLookup: false)
    switch explained.verdict {
    case .fix(let fixed, let target):
        trace("авто: слово «\(word)» -> «\(fixed)»")
        // Из колбэка тапа выходим быстро: правку делаем следующим тиком главного цикла.
        // Сам разделитель проглатываем и допечатаем его в конце — иначе он встанет в текст
        // раньше правки и его пришлось бы стирать отдельным backspace.
        DispatchQueue.main.async {
            applyFix(word: word, separator: character, fixed: fixed, to: target)
        }
        return true
    case .leave:
        trace("авто: слово «\(word)» — оставляю как есть")
        noteRefusal(word, explained)
        return false
    case .unknown:
        // Слово словарю ещё не показывали. Спросим на главном потоке, а разделитель пропустим
        // сейчас: держать его — значит держать колбэк, а это ровно та задержка, из-за которой
        // система снимает перехват. Правка будет догоняющей (см. applyFix).
        let epoch = inputEpoch
        DispatchQueue.main.async {
            evaluateOffTap(word: word, separator: character, layouts: layouts, epoch: epoch)
        }
        return false
    }
}

/// Enter завершает слово не хуже пробела, но чинить после него нечего: сообщение отправлено,
/// строка закрыта, а наши ⌫ прилетят уже в пустое поле. Поэтому Enter придерживаем ровно так
/// же, как разделитель: сначала правка, потом нажатие — и уходит уже исправленное слово.
///
/// Придерживаем не всегда. Пустой буфер и слова, про которые ответ «оставить как есть» уже
/// известен, отпускают Enter немедленно: задержка отправки на ровном месте не нужна, а
/// синтетическое нажатие — лишний способ не отправить сообщение вовсе.
private func handleReturn(code: CGKeyCode, flags: CGEventFlags) -> Bool {
    let word = buffer
    let headUnknown = wordHeadUnknown
    invalidateWord()          // слово закрыто в любом случае
    guard Settings.shared.autoEnabled, !word.isEmpty, !headUnknown else { return false }
    let layouts = activeLayouts(from: autoLayouts)
    // Поколение считаем уже после invalidateWord: сменится оно только если человек успел
    // щёлкнуть мышью или нажать что-то ещё, пока мы держим Enter. Тогда стирать нельзя —
    // курсор уже не там, — но сам Enter вернуть всё равно обязаны.
    let epoch = inputEpoch

    let explained = evaluateExplained(word: word, layouts: layouts, allowLookup: false)
    switch explained.verdict {
    case .leave:
        trace("Enter: слово «\(word)» — оставляю как есть")
        noteRefusal(word, explained)
        return false
    case .fix(let fixed, let target):
        trace("Enter: слово «\(word)» -> «\(fixed)»")
        DispatchQueue.main.async {
            guard inputEpoch == epoch else { postMarked(code, flags: flags); return }
            applyFix(word: word, separator: nil, fixed: fixed, to: target,
                     alreadyOnScreen: true, followUpKey: (code, flags))
        }
        return true
    case .unknown:
        // Ответ знает только словарь. Спрашиваем вне колбэка, а Enter возвращаем в любом
        // случае — и когда починили, и когда чинить оказалось нечего. Проглотить его
        // насовсем значит съесть отправку сообщения.
        dictionaryQueue.async {
            let explained = evaluateExplained(word: word, layouts: layouts)
            DispatchQueue.main.async {
                if inputEpoch == epoch, case .fix(let fixed, let target) = explained.verdict {
                    trace("Enter (вдогонку): слово «\(word)» -> «\(fixed)»")
                    applyFix(word: word, separator: nil, fixed: fixed, to: target,
                             alreadyOnScreen: true, followUpKey: (code, flags))
                } else {
                    trace("Enter (вдогонку): слово «\(word)» — оставляю как есть")
                    if case .leave = explained.verdict { noteRefusal(word, explained) }
                    postMarked(code, flags: flags)
                }
            }
        }
        return true
    }
}

/// Догоняющая проверка: слово уже на экране вместе с разделителем, спрашиваем словарь спокойно.
private func evaluateOffTap(word: String, separator: Character, layouts: [Layout], epoch: Int) {
    dictionaryQueue.async {
        let explained = evaluateExplained(word: word, layouts: layouts)
        guard case .fix(let fixed, let target) = explained.verdict else {
            trace("авто (вдогонку): слово «\(word)» — оставляю как есть")
            noteRefusal(word, explained)
            return
        }
        DispatchQueue.main.async {
            // Пока спрашивали словарь, человек нажал Enter, стрелку или щёлкнул мышью:
            // стирать теперь нечего и опасно — правка отменяется.
            guard inputEpoch == epoch else {
                trace("авто (вдогонку): «\(word)» — ввод ушёл дальше, правку отменяю")
                return
            }
            trace("авто (вдогонку): слово «\(word)» -> «\(fixed)»")
            applyFix(word: word, separator: separator, fixed: fixed, to: target,
                     alreadyOnScreen: true)
        }
    }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    // Свои же события пропускаем мимо — иначе автозамена зациклится сама на себе.
    if event.getIntegerValueField(.eventSourceUserData) == selfMarker {
        // Вычёркиваем их из ожидаемого эха здесь же: иначе список доживёт до таймаута
        // и успеет принять за своё что-нибудь из настоящего ввода.
        if type == .keyDown { _ = consumeEcho(event) }
        return Unmanaged.passUnretained(event)
    }
    switch type {
    case .keyDown:
        if handleKeyDown(event) { return nil }   // проглочено: введём сами после правки
    case .flagsChanged:
        handleFlagsChanged(event)
    case .leftMouseDown, .rightMouseDown:
        invalidateWord()       // курсор уехал — слово больше не наше
    case .tapDisabledByTimeout:
        // Колбэк задумался, и система сняла тап: пока он был снят, часть клавиш прошла мимо
        // нас, в буфере лежит огрызок слова, и проверять его — значит гадать. Начинаем со
        // следующего слова.
        trace("система отключила тап по таймауту — включаю обратно, буфер сброшен")
        DecisionLog.note("система сняла перехват по таймауту — включён обратно, слово сброшено")
        invalidateWord()
        wordHeadUnknown = true   // слово уже началось без нас; дождёмся следующего
        if let tap = activeTap { CGEvent.tapEnable(tap: tap, enable: true) }
    case .tapDisabledByUserInput:
        // Снято не за медлительность, а системой по своим причинам — на деле это приходит
        // следом за нашим же переключением раскладки, когда никто ничего не печатает.
        // Считать это потерей клавиш нельзя: так каждый хоткей, которому нечего было
        // перебивать, обнулял слежение и глушил починку следующего слова — порочный круг,
        // в котором хоткей «не работает» раз за разом. Просто включаем тап обратно.
        trace("система отключила тап (user input) — включаю обратно, буфер цел")
        DecisionLog.note("система сняла перехват (user input) — включён обратно")
        if let tap = activeTap { CGEvent.tapEnable(tap: tap, enable: true) }
    default:
        break
    }
    return Unmanaged.passUnretained(event)
}

private var activeTap: CFMachPort?

/// Тап не выключаем никогда: он нужен и для двойного Shift. Автомат — отдельный флаг.
var isAutoModeEnabled: Bool { Settings.shared.autoEnabled }

func setAutoMode(enabled: Bool) {
    Settings.shared.autoEnabled = enabled
    buffer = ""
}

/// Что вызвать по двойному Shift. Ставится демоном.
var onDoubleShift: (() -> Void)?
private var lastShiftPress: Date?
private var shiftWasDown = false

/// Двойное нажатие Shift подряд — привычный по Punto Switcher жест.
private func handleFlagsChanged(_ event: CGEvent) {
    let isDown = event.flags.contains(.maskShift)
    defer { shiftWasDown = isDown }
    guard Settings.shared.useDoubleShift, isDown, !shiftWasDown else { return }

    let now = Date()
    if let previous = lastShiftPress, now.timeIntervalSince(previous) < 0.4 {
        lastShiftPress = nil
        buffer = ""
        DispatchQueue.main.async { onDoubleShift?() }
    } else {
        lastShiftPress = now
    }
}

/// Поднимает наблюдение за клавиатурой. Возвращает false, если система не дала тап.
func startAutoMode(layouts: [Layout]) -> Bool {
    autoLayouts = layouts

    let mask = (1 << CGEventType.keyDown.rawValue)
        | (1 << CGEventType.flagsChanged.rawValue)
        | (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.rightMouseDown.rawValue)

    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,          // перехватываем: разделитель придерживаем до правки
        eventsOfInterest: CGEventMask(mask),
        callback: tapCallback,
        userInfo: nil
    ) else { return false }

    dictionaryQueue.async { warmUpDictionaries(layouts) }
    trace("тап создан, раскладок: \(layouts.count), автомат: \(Settings.shared.autoEnabled)")
    activeTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
}
