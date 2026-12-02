import Foundation

public struct SwiftQualityRules: Codable, Sendable {
    public var maximumMethodLines = 40
    public var maximumComplexity = 10
    public var maximumNesting = 4
    public var maximumClassLines = 250
    public var maximumParameters = 5
    public var minimumResponsibilitySignals = 2
    public var minimumRepeatedEnumSwitches = 2
    public var maximumInheritanceDepth = 2
    public var maximumProtocolRequirements = 8

    public init() {}
}

public enum SourceQualityRule: String, Codable, CaseIterable, Sendable {
    case methodLength = "Long method"
    case complexity = "High cyclomatic complexity"
    case nesting = "Deep nesting"
    case classSize = "Large class"
    case parameterCount = "Too many parameters"
    case responsibility = "SRP · Multiple responsibility signals"
    case openClosed = "OCP · Repeated enum branching"
    case substitution = "LSP · Override terminates execution"
    case interfaceSegregation = "ISP · Divergent protocol usage"
    case dependencyInversion = "DIP · Locally created concrete dependency"
    case encapsulation = "Encapsulation · Publicly writable storage"
    case inheritance = "Inheritance · Deep local hierarchy"
    case abstractionSize = "Abstraction · Large protocol"

    public var designEvidence: DesignEvidenceKind? {
        switch self {
        case .responsibility, .openClosed, .substitution, .interfaceSegregation, .dependencyInversion:
            return .heuristic
        case .encapsulation, .inheritance, .abstractionSize:
            return .measured
        default:
            return nil
        }
    }
}

public enum DesignEvidenceKind: String, CaseIterable, Sendable {
    case heuristic = "Heuristic"
    case measured = "Measured syntax"
}

public enum SourceQualityImportance: String, Codable, Sendable {
    case high = "High"
    case medium = "Medium"
    case advisory = "Advisory"
}

public struct SourceQualityPoint: Identifiable, Codable, Equatable, Sendable {
    public var id: Int { offset }
    public let line: Int
    public let construct: String
    let offset: Int
}

public struct SourceQualityFinding: Identifiable, Codable, Sendable {
    public var id: String { "\(path):\(startLine):\(offset):\(rule.rawValue)" }
    public let path: String
    public let kind: CodeQualityFileKind
    public let startLine: Int
    public let endLine: Int
    public let rule: SourceQualityRule
    public let declarationName: String
    public let measuredValue: Int
    public let threshold: Int
    public let points: [SourceQualityPoint]
    public let evidence: String
    public let importance: SourceQualityImportance
    public let recommendation: String
    let offset: Int
    public internal(set) var reviewAnchor: String? = nil
    public internal(set) var reviewFingerprint: String? = nil

    public func highlights(line: Int) -> Bool {
        points.isEmpty ? (startLine...endLine).contains(line) : points.contains { $0.line == line }
    }
}

/// Lightweight structural analysis of Swift source without compiling the repository.
enum SwiftQualityAnalyzer {
    private struct Token {
        let text: String
        let line: Int
        var contributesCodeLine: Bool { !["{", "}", ";"].contains(text) }
    }

    private static let controls: Set<String> = ["if", "else", "guard", "for", "while", "repeat", "switch", "do", "catch"]
    private static let declarations: Set<String> = ["func", "init", "deinit", "subscript", "class", "struct", "enum", "actor", "protocol", "extension"]
    private static let memberStarts = declarations.union(["let", "var", "typealias", "associatedtype", "case", "import"])
    static func analyze(_ source: String, path: String, kind: CodeQualityFileKind,
                        rules: SwiftQualityRules) -> [SourceQualityFinding] {
        let tokens = tokenize(source)
        let pairs = delimiterPairs(tokens)
        var findings: [SourceQualityFinding] = []
        var bodies: [Int: Int] = [:]
        var signatures: [Int: (parameters: Int, start: Int, end: Int)] = [:]
        let callable: Set<String> = ["func", "init", "deinit", "subscript"]

        for index in tokens.indices {
            let keyword = tokens[index].text
            guard declarations.contains(keyword), index + 1 < tokens.count else { continue }
            if index > 0, [".", "import"].contains(tokens[index - 1].text) { continue }
            if keyword == "class", ["func", "var", "subscript"].contains(tokens[index + 1].text) { continue }

            if callable.contains(keyword), keyword != "deinit" {
                let name = index + 1
                let operatorTokens: Set<String> = ["<", ">", "=", "+", "-", "*", "/", "%", "!", "?", "&", "|", "^", "~", "."]
                var start = keyword == "func" ? name + 1 : name
                if keyword == "func", operatorTokens.contains(tokens[name].text) {
                    while start < tokens.count, operatorTokens.contains(tokens[start].text),
                          tokens[start].line == tokens[name].line { start += 1 }
                }
                guard let open = parameterStart(tokens, from: start), let close = pairs[open] else { continue }
                signatures[index] = (parameterCount(tokens, pairs: pairs, in: (open + 1)..<close), open, close)
            }
            let start = signatures[index].map { $0.end + 1 } ?? index + 1
            if let body = bodyStart(tokens, pairs: pairs, from: start), pairs[body] != nil {
                bodies[index] = body
            }
        }
        let declarationEnds = Dictionary(uniqueKeysWithValues: bodies.compactMap { declaration, body in
            pairs[body].map { (declaration, $0) }
        })
        let codeTokens = tokens.filter(\.contributesCodeLine)
        let sourceLines = Array(Set(codeTokens.map(\.line))).sorted()

        for index in tokens.indices {
            let keyword = tokens[index].text
            guard declarations.contains(keyword), index + 1 < tokens.count else { continue }
            let name = ["func", "class", "struct", "enum", "actor", "protocol", "extension"].contains(keyword)
                ? tokens[index + 1].text : keyword
            let startLine = tokens[index].line

            func emit(_ rule: SourceQualityRule, end: Int, measured: Int, threshold: Int,
                      points: [SourceQualityPoint] = [], evidence: String,
                      importance: SourceQualityImportance, recommendation: String) {
                findings.append(SourceQualityFinding(path: path, kind: kind, startLine: startLine,
                                                     endLine: tokens[end].line, rule: rule,
                                                     declarationName: name, measuredValue: measured,
                                                     threshold: threshold, points: points, evidence: evidence,
                                                     importance: importance, recommendation: recommendation,
                                                     offset: index))
            }

            if let signature = signatures[index], signature.parameters > max(0, rules.maximumParameters) {
                emit(.parameterCount, end: signature.end, measured: signature.parameters, threshold: max(0, rules.maximumParameters),
                     evidence: "\(name) declares \(signature.parameters) parameters (limit \(max(0, rules.maximumParameters))).",
                     importance: .medium,
                     recommendation: "Group parameters that describe the same input into a named value type and pass that value to \(name).")
            }
            guard let body = bodies[index], let end = declarationEnds[index] else { continue }
            let endLine = tokens[end].line
            if callable.contains(keyword) {
                let bodyTokens = tokens[(body + 1)..<end]
                let first = bodyTokens.first(where: \.contributesCodeLine)
                let last = bodyTokens.last(where: \.contributesCodeLine)
                let lines = first.flatMap { start in
                    last.map { lineCount(sourceLines, from: start.line, through: $0.line) }
                } ?? 0
                if lines > max(0, rules.maximumMethodLines) {
                    emit(.methodLength, end: end, measured: lines, threshold: max(0, rules.maximumMethodLines),
                         evidence: "\(name) spans \(lines) code lines in its body (limit \(max(0, rules.maximumMethodLines))).",
                         importance: .medium,
                         recommendation: "Extract a block with a distinct purpose from \(name) into a named helper with explicit inputs and output.")
                }
                let flow = measureFlow(tokens, pairs: pairs, declarations: declarationEnds, body: body, end: end)
                let complexity = 1 + flow.branches.count
                if complexity > max(0, rules.maximumComplexity) {
                    emit(.complexity, end: end, measured: complexity, threshold: max(0, rules.maximumComplexity),
                         points: flow.branches,
                         evidence: "\(name) has estimated cyclomatic complexity \(complexity) (limit \(max(0, rules.maximumComplexity))).",
                         importance: .high,
                         recommendation: "Extract branch-specific work or compound predicates from \(name) and add tests for each resulting decision path.")
                }
                if flow.nesting.count > max(0, rules.maximumNesting), let deepest = flow.nesting.last {
                    emit(.nesting, end: end, measured: flow.nesting.count, threshold: max(0, rules.maximumNesting),
                         points: flow.nesting,
                         evidence: "\(name) reaches \(flow.nesting.count) control-flow levels at line \(deepest.line) (limit \(max(0, rules.maximumNesting))).",
                         importance: .medium,
                         recommendation: "Review the branch at line \(deepest.line). Return early for rejected inputs or extract the inner branch into a helper.")
                }
            }
            if keyword == "class" {
                let lines = lineCount(sourceLines, from: startLine, through: endLine)
                if lines > max(0, rules.maximumClassLines) {
                    emit(.classSize, end: end, measured: lines, threshold: max(0, rules.maximumClassLines),
                         evidence: "\(name) spans \(lines) code lines (limit \(max(0, rules.maximumClassLines))).",
                         importance: .medium,
                         recommendation: "Group related methods and state in \(name), then extract one independent group into a focused collaborator.")
                }
            }
        }
        return findings
    }

    private static func lineCount(_ lines: [Int], from first: Int, through last: Int) -> Int {
        func lowerBound(_ target: Int) -> Int {
            var low = 0
            var high = lines.count
            while low < high {
                let mid = (low + high) / 2
                if lines[mid] < target { low = mid + 1 } else { high = mid }
            }
            return low
        }
        return lowerBound(last + 1) - lowerBound(first)
    }

    private static func delimiterPairs(_ tokens: [Token]) -> [Int: Int] {
        let closes = [")": "(", "]": "[", "}": "{"]
        var stack: [Int] = []
        var pairs: [Int: Int] = [:]
        for index in tokens.indices {
            let token = tokens[index].text
            if ["(", "[", "{"].contains(token) { stack.append(index) }
            if let open = closes[token], let last = stack.last, tokens[last].text == open {
                pairs[last] = index
                stack.removeLast()
            }
        }
        return pairs
    }

    private static func parameterStart(_ tokens: [Token], from start: Int) -> Int? {
        var genericDepth = 0
        for index in start..<tokens.count {
            switch tokens[index].text {
            case "<": genericDepth += 1
            case ">": genericDepth -= 1
            case "(" where genericDepth == 0: return index
            case "?", "!": continue
            case ":" where genericDepth > 0, "," where genericDepth > 0: continue
            default:
                if genericDepth == 0 || ["{", "}", ";"].contains(tokens[index].text) { return nil }
            }
        }
        return nil
    }

    private static func parameterCount(_ tokens: [Token], pairs: [Int: Int], in range: Range<Int>) -> Int {
        // A parameter declaration has a colon at signature level. Colons in
        // defaults (including ternaries) only count once per parameter.
        var count = 0
        var hasColon = false
        var angleDepth = 0
        var inDefault = false
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let token = tokens[cursor].text
            if let close = pairs[cursor] {
                cursor = close + 1
                continue
            }
            if token == "<", !inDefault, tokens.indices.contains(cursor + 1),
               tokens[cursor + 1].text.first?.isLetter == true {
                angleDepth += 1
            }
            if token == ">", angleDepth > 0 { angleDepth -= 1 }
            if angleDepth == 0 {
                if token == ":", !hasColon { count += 1; hasColon = true }
                if token == "=" { inDefault = true }
                if token == "," {
                    hasColon = false
                    inDefault = false
                }
            }
            cursor += 1
        }
        return count
    }

    private static func bodyStart(_ tokens: [Token], pairs: [Int: Int], from start: Int) -> Int? {
        var cursor = start
        while cursor < tokens.count {
            let token = tokens[cursor].text
            if token == "{" { return cursor }
            if token == "}" || token == ";" || token == "=" || memberStarts.contains(token) { return nil }
            cursor = (pairs[cursor] ?? cursor) + 1
        }
        return nil
    }

    private static func point(_ tokens: [Token], at index: Int) -> SourceQualityPoint {
        let token = tokens[index]
        let construct = token.text == " ? " ? "?:" : token.text
        return SourceQualityPoint(line: token.line, construct: construct, offset: index)
    }

    private static func measureFlow(_ tokens: [Token], pairs: [Int: Int], declarations: [Int: Int],
                                    body: Int, end: Int) -> (branches: [SourceQualityPoint], nesting: [SourceQualityPoint]) {
        let expressionDecisions: Set<String> = ["&&", "||", " ? "]
        let decisions = expressionDecisions.union(["if", "guard", "for", "while", "repeat", "case", "catch"])
        var branches: [SourceQualityPoint] = []
        var deepest: [SourceQualityPoint] = []
        var openControls: [(close: Int, point: SourceQualityPoint)] = []
        var pending: Int?
        var cursor = body + 1
        var repeatTails: Set<Int> = []
        while cursor < end {
            while let control = openControls.last, control.close < cursor { openControls.removeLast() }
            if let nestedEnd = declarations[cursor] {
                cursor = nestedEnd + 1
                continue
            }
            let token = tokens[cursor].text
            let previous = tokens[cursor - 1].text
            if decisions.contains(token), previous != ".", !repeatTails.contains(cursor),
               !(token == "case" && ["if", "guard", "for", "while"].contains(previous)) {
                branches.append(point(tokens, at: cursor))
            }
            if let control = pending, token == "(", let close = pairs[cursor], tokens[control].text != "else" {
                // The condition may contain closure arguments. Keep their boolean
                // operators visible while reserving the next statement brace.
                if close < end {
                    for part in (cursor + 1)..<close where expressionDecisions.contains(tokens[part].text) {
                        branches.append(point(tokens, at: part))
                    }
                    cursor = close + 1
                    continue
                }
            }
            if controls.contains(token), previous != ".", !repeatTails.contains(cursor) {
                // The else body belongs to guard; an else-if starts a sibling branch.
                if !(token == "else" && pending.map({ tokens[$0].text }) == "guard") { pending = cursor }
            } else if token == "}", pending != nil {
                pending = nil
            } else if token == "{", let control = pending, let close = pairs[cursor] {
                if tokens[control].text == "repeat", close + 1 < end, tokens[close + 1].text == "while" {
                    repeatTails.insert(close + 1)
                }
                openControls.append((close, point(tokens, at: control)))
                if openControls.count > deepest.count {
                    deepest = openControls.map(\.point)
                }
                pending = nil
            }
            cursor += 1
        }
        return (branches, deepest)
    }

    private static func tokenize(_ source: String) -> [Token] {
        let bytes = Array(source.utf8)
        var tokens: [Token] = []
        var cursor = 0
        var line = 1

        func byte(_ offset: Int = 0) -> UInt8? {
            let index = cursor + offset
            return index < bytes.count ? bytes[index] : nil
        }
        func advance() {
            if byte() == 10 || (byte() == 13 && byte(1) != 10) { line += 1 }
            cursor += 1
        }
        func word(_ value: UInt8) -> Bool {
            value >= 128 || value == 95 || (48...57).contains(value) ||
                (65...90).contains(value) || (97...122).contains(value)
        }
        func whitespace(_ value: UInt8?) -> Bool {
            guard let value else { return false }
            return value == 32 || (9...13).contains(value)
        }
        func bareRegexEnd() -> Int? {
            // A slash after these tokens can open an expression. Skip a bare
            // regex only when its closing slash is present on the same line.
            guard tokens.last.map({ ["=", "(", "[", ",", "return", ":"].contains($0.text) }) == true,
                  !whitespace(byte(1)) else { return nil }
            var offset = 1
            var inCharacterClass = false
            while let value = byte(offset), value != 10, value != 13 {
                switch value {
                case 92:
                    if byte(offset + 1) == 10 || byte(offset + 1) == 13 { return nil }
                    offset += 1
                case 91: inCharacterClass = true
                case 93: inCharacterClass = false
                case 47 where !inCharacterClass:
                    return whitespace(byte(offset - 1)) ? nil : cursor + offset + 1
                default: break
                }
                offset += 1
            }
            return nil
        }
        func hashes(after offset: Int, count: Int) -> Bool {
            (0..<count).allSatisfy { byte(offset + $0) == 35 }
        }
        func skipLiteral(marker: UInt8, width: Int, pounds: Int, depth: Int = 0) {
            cursor += pounds + width
            while cursor < bytes.count {
                if byte() == marker, (0..<width).allSatisfy({ byte($0) == marker }),
                   hashes(after: width, count: pounds) {
                    cursor += width + pounds
                    return
                }
                if byte() == 92, hashes(after: 1, count: pounds), byte(pounds + 1) != nil {
                    cursor += 1 + pounds
                    if byte() == 40, depth < 32 {
                        skipInterpolation(depth: depth + 1)
                    } else { advance() }
                } else { advance() }
            }
        }
        func skipComment() -> Bool {
            if byte() == 47, byte(1) == 47 {
                while let value = byte(), value != 10, value != 13 { advance() }
                return true
            }
            guard byte() == 47, byte(1) == 42 else { return false }
            cursor += 2
            var depth = 1
            while cursor < bytes.count, depth > 0 {
                if byte() == 47, byte(1) == 42 { depth += 1; cursor += 2 }
                else if byte() == 42, byte(1) == 47 { depth -= 1; cursor += 2 }
                else { advance() }
            }
            return true
        }
        func skipInterpolation(depth: Int) {
            var parentheses = 1
            cursor += 1
            while cursor < bytes.count, parentheses > 0 {
                if skipComment() { continue }
                var pounds = 0
                while byte(pounds) == 35 { pounds += 1 }
                if byte(pounds) == 34 {
                    let width = byte(pounds + 1) == 34 && byte(pounds + 2) == 34 ? 3 : 1
                    skipLiteral(marker: 34, width: width, pounds: pounds, depth: depth)
                    continue
                }
                if byte() == 40 { parentheses += 1 }
                if byte() == 41 { parentheses -= 1 }
                advance()
            }
        }

        while let value = byte() {
            if whitespace(value) { advance(); continue }
            if skipComment() { continue }
            let start = cursor
            let tokenLine = line
            var pounds = 0
            while byte(pounds) == 35 { pounds += 1 }
            if byte(pounds) == 34 {
                let width = byte(pounds + 1) == 34 && byte(pounds + 2) == 34 ? 3 : 1
                skipLiteral(marker: 34, width: width, pounds: pounds)
                tokens.append(Token(text: "<literal>", line: tokenLine))
                continue
            }
            if pounds > 0, byte(pounds) == 47 {
                skipLiteral(marker: 47, width: 1, pounds: pounds)
                tokens.append(Token(text: "<literal>", line: tokenLine))
                continue
            }
            if value == 47, let end = bareRegexEnd() {
                cursor = end
                tokens.append(Token(text: "<literal>", line: tokenLine))
                continue
            }
            if value == 63, cursor > 0, whitespace(bytes[cursor - 1]), whitespace(byte(1)) {
                advance()
                tokens.append(Token(text: " ? ", line: tokenLine))
                continue
            }
            if value == 96 {
                advance()
                while let part = byte(), part != 96, part != 10, part != 13 { advance() }
                if byte() == 96 { advance() }
            } else if word(value) {
                advance()
                while let part = byte(), word(part) { advance() }
            } else if (value == 38 || value == 124), byte(1) == value {
                cursor += 2
            } else {
                advance()
            }
            tokens.append(Token(text: String(decoding: bytes[start..<cursor], as: UTF8.self), line: tokenLine))
        }
        return tokens
    }
}


public enum FindingReviewStatus: String, CaseIterable, Codable, Sendable {
    case notReviewed
    case acceptable
    case refactoringNeeded
    case falsePositive

    public var title: String {
        switch self {
        case .notReviewed: "Not Reviewed"
        case .acceptable: "Reviewed — Acceptable by Design"
        case .refactoringNeeded: "Reviewed — Refactoring Needed"
        case .falsePositive: "False Positive"
        }
    }
}

public struct FindingReviewKey: Hashable, Codable, Sendable {
    public let repository: String
    public let revision: String
    public let rule: SourceQualityRule
    public let path: String
    public let element: String
    public let fingerprint: String

    public init?(root: URL, revision: String, finding: SourceQualityFinding) {
        guard let anchor = finding.reviewAnchor, let fingerprint = finding.reviewFingerprint else { return nil }
        self.repository = Self.repositoryPath(root)
        self.revision = revision
        self.rule = finding.rule
        self.path = finding.path
        self.element = anchor
        self.fingerprint = fingerprint
    }

    static func repositoryPath(_ root: URL) -> String {
        root.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

public struct FindingReview: Codable, Sendable {
    public let key: FindingReviewKey
    public let declaration: String
    public let startLine: Int
    public let status: FindingReviewStatus
    public let comment: String?
    public let date: Date

    public init(key: FindingReviewKey, finding: SourceQualityFinding,
                status: FindingReviewStatus, comment: String? = nil) {
        self.key = key
        declaration = finding.declarationName
        startLine = finding.startLine
        self.status = status
        self.comment = comment.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        date = Date()
    }
}

public struct DesignReviewGuidance: Sendable {
    public let risk: String
    public let acceptableWhen: String
    public let confidence: String
    public let limitation: String
}

extension SourceQualityRule {
    public var reviewGuidance: DesignReviewGuidance? {
        switch self {
        case .responsibility:
            DesignReviewGuidance(risk: "If these operations evolve independently, the same type must change for unrelated reasons.",
                                 acceptableWhen: "A small coordinator can own one workflow that deliberately combines these operations.",
                                 confidence: "Context required",
                                 limitation: "API families are identified syntactically. Call ownership and reasons for change require review.")
        case .openClosed:
            DesignReviewGuidance(risk: "Adding a case may require coordinated changes at several sites.",
                                 acceptableWhen: "Exhaustive switches are useful for a closed enum whose clients deliberately apply different policies.",
                                 confidence: "Moderate for the repeated pattern",
                                 limitation: "Only matching case syntax on explicitly typed parameters is considered. Future extension needs are unknown.")
        case .substitution:
            DesignReviewGuidance(risk: "A caller using the base type could encounter a trap for an operation it expects to work.",
                                 acceptableWhen: "The documented contract forbids this operation or all supported callers exclude it.",
                                 confidence: "Moderate for the matching override",
                                 limitation: "A matching local signature and the first call are visible. Behavioral contracts and reachable callers require review.")
        case .interfaceSegregation:
            DesignReviewGuidance(risk: "Clients using separate capabilities may inherit coupling to unrelated requirements.",
                                 acceptableWhen: "The protocol models a cohesive role, or matching defaults already make unused operations practical.",
                                 confidence: "Context required",
                                 limitation: "Usage, defaults and conformances are counted from scanned syntax. Generic use, conditional defaults and external clients may be missing.")
        case .dependencyInversion:
            DesignReviewGuidance(risk: "Creating the concrete dependency inside the consumer fixes its construction and makes substitution harder.",
                                 acceptableWhen: "The dependency is a stable value or implementation detail with no useful alternate behavior.",
                                 confidence: "Moderate for the construction pattern",
                                 limitation: "Only explicit matching type annotations and initializers are resolved. The need for substitution is a design decision.")
        case .encapsulation:
            DesignReviewGuidance(risk: "Writes through the public setter can trigger observers or modify shared state outside the type’s update paths.",
                                 acceptableWhen: "Public configuration is part of the API and its side effects, invariants and synchronization are documented.",
                                 confidence: "High for the observed declaration",
                                 limitation: "Syntax establishes setter access and context. It does not establish an invariant, a data race or an unsafe API.")
        case .inheritance:
            DesignReviewGuidance(risk: "Behavior may depend on overrides and initialization spread across several levels.",
                                 acceptableWhen: "Each level has a clear contract and the hierarchy represents stable substitutable roles.",
                                 confidence: "High for the locally matched links",
                                 limitation: "Only unambiguous local superclass names are counted. External links and substitutability require review.")
        case .abstractionSize:
            DesignReviewGuidance(risk: "A broad protocol can increase the work required to implement or test a narrow capability.",
                                 acceptableWhen: "Requirements describe one cohesive role or defaults cover typical conformers.",
                                 confidence: "High for the declared requirement count",
                                 limitation: "Size is a measurement. Cohesion depends on usage, defaults and conformances, including code outside the scan.")
        default:
            nil
        }
    }
}
