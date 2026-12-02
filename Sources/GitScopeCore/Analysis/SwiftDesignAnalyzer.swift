import CryptoKit
import Foundation
import SwiftParser
import SwiftSyntax

/// Collects syntax facts per file and resolves only unambiguous names in the scanned source.
struct SwiftDesignAnalysis {
    private var types: [DesignType] = []
    private var clients: [DesignClient] = []
    private var extensions: [DesignExtension] = []

    mutating func scan(_ source: String, path: String, kind: CodeQualityFileKind) {
        let tree = Parser.parse(source: source)
        let visitor = DesignVisitor(file: DesignFile(path: path, kind: kind,
                                                     locations: SourceLocationConverter(fileName: path, tree: tree)))
        visitor.walk(tree)
        types.append(contentsOf: visitor.types)
        clients.append(contentsOf: visitor.clients)
        extensions.append(contentsOf: visitor.extensions)
    }

    func findings(rules: SwiftQualityRules) -> [SourceQualityFinding] {
        let names = Dictionary(grouping: types, by: \.name)
        var results: [SourceQualityFinding] = []
        func emit(_ rule: SourceQualityRule, at site: DesignSite, name: String,
                  value: Int, limit: Int, detail: String, advice: String,
                  points: [DesignSite] = [], relatedEvidence: [String] = []) {
            let inputs = [site.syntaxDigest, String(value), String(limit)] + points.map(\.syntaxDigest) + relatedEvidence
            results.append(SourceQualityFinding(path: site.path, kind: site.kind,
                                                startLine: site.start, endLine: site.end, rule: rule,
                                                declarationName: name, measuredValue: value, threshold: limit,
                                                points: points.filter { $0.path == site.path }.map(\.point),
                                                evidence: detail, importance: .advisory,
                                                recommendation: advice, offset: site.offset,
                                                reviewAnchor: site.anchor,
                                                reviewFingerprint: Self.digest(inputs)))
        }
        func localType(_ name: String) -> DesignType? {
            guard let candidates = names[name], candidates.count == 1, let type = candidates.first,
                  type.topLevel else { return nil }
            return type
        }

        let extensionsByType = Dictionary(grouping: extensions, by: \.target)
        var conformers: [String: Set<String>] = [:]
        for type in types where type.form != .protocolType {
            for name in type.inherited { conformers[name, default: []].insert(type.site.anchor) }
        }
        for item in extensions where localType(item.target)?.form != .protocolType {
            for name in item.inherited { conformers[name, default: []].insert(item.target) }
        }
        func protocolContext(_ type: DesignType) -> (text: String, identity: [String], defaultedNames: Set<String>) {
            let defaults = Set(extensionsByType[type.name, default: []].flatMap(\.implemented))
                .intersection(type.requirementSignatures).sorted()
            let known = conformers[type.name, default: []].sorted()
            let defaultSummary = defaults.isEmpty ? "none found" : defaults.prefix(5).joined(separator: ", ")
            let conformerSummary = known.isEmpty ? "none found" : known.prefix(5).joined(separator: ", ")
            let defaulted = Set(defaults)
            let byName = Dictionary(grouping: type.requirements, by: \.name)
            let covered = Set(byName.compactMap { name, requirements in
                requirements.allSatisfy { defaulted.contains($0.site.label) } ? name : nil
            })
            return ("Default implementations with matching syntax: \(defaults.count) (\(defaultSummary)). Known conformers: \(known.count) (\(conformerSummary)).",
                    ["defaults"] + defaults + ["conformers"] + known, covered)
        }

        let responsibilityLimit = max(2, rules.minimumResponsibilitySignals)
        let inheritanceLimit = max(1, rules.maximumInheritanceDepth)
        let requirementLimit = max(0, rules.maximumProtocolRequirements)
        for type in types {
            let areas = type.responsibilities
            if areas.count >= responsibilityLimit {
                emit(.responsibility, at: type.site, name: type.name, value: areas.count, limit: responsibilityLimit,
                     detail: "Heuristic SRP signal in \(type.name). API families include \(areas.keys.sorted().map { family in "\(family) (\(areas[family, default: []].map(\.label).joined(separator: ", ")))" }.joined(separator: ", ")).",
                     advice: "If these operations change independently, extract the \(areas.keys.sorted()[0]) work into a focused collaborator.",
                     points: areas.values.flatMap { $0 }.sorted { $0.offset < $1.offset })
            }

            for property in type.exposedProperties {
                emit(.encapsulation, at: property, name: type.name, value: 1, limit: 0,
                     detail: "\(property.label) has a publicly writable stored setter and \(property.context).",
                     advice: "Identify which updates must be validated or coordinated. If the current setter is public API, keep it compatible while introducing a validated update path. Consider narrowing access only with an explicit migration plan.",
                     points: [property], relatedEvidence: [property.context])
            }

            if type.form == .classType {
                var chain: [DesignType] = []
                var seen = Set([type.name])
                var next = type.parent
                while let name = next, let parent = localType(name), parent.form == .classType {
                    guard seen.insert(name).inserted else {
                        chain.removeAll()
                        break
                    }
                    chain.append(parent)
                    next = parent.parent
                }
                if chain.count > inheritanceLimit {
                    let hierarchy = ([type] + chain).map(\.name).joined(separator: " → ")
                    emit(.inheritance, at: type.site, name: type.name, value: chain.count, limit: inheritanceLimit,
                         detail: "\(chain.count) locally resolved superclass links in \(hierarchy).",
                         advice: "Review which inherited behavior this type uses. Consider extracting a collaborator for behavior shared across several levels.",
                         points: [type.site], relatedEvidence: chain.map(\.anchorName))
                }
                for method in type.overrides {
                    let inherited = chain.lazy.compactMap { $0.methods[method.signature] }.first
                    guard let inherited else { continue }
                    let base = " A matching base declaration is at \(inherited.path):\(inherited.start)."
                    emit(.substitution, at: method.site, name: method.signature, value: 1, limit: 0,
                         detail: "This override immediately calls \(method.failure.label).\(base)",
                         advice: "Check the base contract and preserve its public entry point. Implement the expected behavior, or introduce a narrower capability and migrate callers before deprecating the old path.",
                         points: [method.failure, inherited])
                }
            }

            for dependency in type.dependencies {
                guard let resolved = localType(dependency.type), [.classType, .structure, .actor].contains(resolved.form),
                      dependency.type != type.name else { continue }
                emit(.dependencyInversion, at: dependency.site, name: type.name, value: 1, limit: 0,
                     detail: "\(dependency.site.label) stores \(dependency.type) and initializes it with \(dependency.type)(…) inside the consumer.",
                     advice: "If callers need substitution, add an initializer that accepts a focused dependency interface. Keep existing public initializers forwarding to the default implementation.",
                     points: [dependency.site])
            }

            if type.form == .protocolType, type.requirements.count > requirementLimit {
                let context = protocolContext(type)
                emit(.abstractionSize, at: type.site, name: type.name,
                     value: type.requirements.count, limit: requirementLimit,
                     detail: "\(type.name) declares \(type.requirements.count) own requirements. \(context.text)",
                     advice: "Compare requirements with client usage and defaults. Where independent capabilities emerge, add focused protocols while preserving the existing composed API.",
                     points: type.requirements.map(\.site), relatedEvidence: context.identity)
            }
        }

        let groupedClients = Dictionary(grouping: clients, by: \.type)
        for (name, users) in groupedClients {
            guard let type = localType(name) else { continue }
            if type.form == .enumeration {
                let switches = users.flatMap(\.switches).filter { item in
                    item.cases.intersection(type.enumCases).count >= 2 && item.cases.isSubset(of: type.enumCases)
                }
                let limit = max(2, rules.minimumRepeatedEnumSwitches)
                if switches.count >= limit {
                    let related = switches.map { $0.site.syntaxDigest }.sorted()
                    for item in switches {
                        let others = switches.prefix(4).filter { $0.site != item.site }.prefix(3)
                            .map { "\($0.site.path):\($0.site.start)" }.joined(separator: ", ")
                        emit(.openClosed, at: item.site, name: name, value: switches.count, limit: limit,
                             detail: "\(switches.count) switches inspect cases of \(name). Other sites include \(others).",
                             advice: "If new variants routinely add branches at these sites, centralize the shared behavior on \(name) or in a strategy.",
                             points: [item.site], relatedEvidence: related)
                    }
                }
            }
            if type.form == .protocolType {
                let requirements = type.requirementNames
                let context = protocolContext(type)
                let profiles = Dictionary(grouping: users) { user in
                    requirements.intersection(user.members.keys)
                }
                let partial = profiles.keys.filter { !$0.isEmpty && $0.count < requirements.count }
                    .sorted { $0.sorted().lexicographicallyPrecedes($1.sorted()) }
                for used in partial {
                    guard let otherUsed = partial.first(where: {
                        !$0.isSubset(of: used) && !used.isSubset(of: $0)
                            && !($0.symmetricDifference(used).isSubset(of: context.defaultedNames))
                    }), let other = profiles[otherUsed]?.first else { continue }
                    for user in profiles[used, default: []] {
                        let points = used.compactMap { user.members[$0] }.sorted { $0.offset < $1.offset }
                        emit(.interfaceSegregation, at: user.site, name: name, value: used.count,
                             limit: requirements.count,
                             detail: "This \(name) client uses \(used.sorted().joined(separator: ", ")). A client at \(other.site.path):\(other.site.start) uses \(otherUsed.sorted().joined(separator: ", ")). \(context.text)",
                             advice: "Consider separate capability protocols for these client groups. Keep a composed protocol for clients that need the full interface.",
                             points: points, relatedEvidence: [type.site.syntaxDigest, otherUsed.sorted().joined(separator: ",")] + context.identity)
                    }
                }
            }
        }
        return results
    }

    fileprivate static func digest(_ fields: [String]) -> String {
        let framed = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private struct DesignSite: Equatable {
    let path: String
    let kind: CodeQualityFileKind
    let start: Int
    let end: Int
    let offset: Int
    let label: String
    let anchor: String
    let syntaxDigest: String
    var context = ""

    var point: SourceQualityPoint { SourceQualityPoint(line: start, construct: label, offset: offset) }
}

private struct DesignFile {
    let path: String
    let kind: CodeQualityFileKind
    let locations: SourceLocationConverter

    func site(_ node: some SyntaxProtocol, _ label: String, through ending: (any SyntaxProtocol)? = nil,
              anchorSuffix: String = "", context: String = "") -> DesignSite {
        let start = node.positionAfterSkippingLeadingTrivia
        let end = AbsolutePosition(utf8Offset: max(start.utf8Offset, (ending?.endPositionBeforeTrailingTrivia ?? node.endPositionBeforeTrailingTrivia).utf8Offset - 1))
        var parents: [String] = []
        var parent = node.parent
        while let current = parent {
            if let name = current.as(ClassDeclSyntax.self)?.name.text
                ?? current.as(StructDeclSyntax.self)?.name.text
                ?? current.as(ActorDeclSyntax.self)?.name.text
                ?? current.as(EnumDeclSyntax.self)?.name.text
                ?? current.as(ProtocolDeclSyntax.self)?.name.text {
                parents.append(name)
            } else if let function = current.as(FunctionDeclSyntax.self) {
                parents.append(functionSignature(function))
            } else if let initializer = current.as(InitializerDeclSyntax.self) {
                parents.append(signature("init", initializer.signature.parameterClause.parameters))
            } else if let ext = current.as(ExtensionDeclSyntax.self) {
                parents.append(ext.extendedType.trimmedDescription)
            }
            parent = current.parent
        }
        let anchor = (Array(parents.reversed()) + [label + anchorSuffix]).joined(separator: ".")
        let tokens = node.tokens(viewMode: .sourceAccurate).map(\.text)
        return DesignSite(path: path, kind: kind, start: locations.location(for: start).line,
                          end: locations.location(for: end).line, offset: start.utf8Offset, label: label,
                          anchor: anchor, syntaxDigest: SwiftDesignAnalysis.digest(tokens), context: context)
    }
}

private struct DesignType {
    enum Form { case classType, structure, actor, enumeration, protocolType }

    let name: String
    let form: Form
    let site: DesignSite
    let topLevel: Bool
    var parent: String?
    var inherited: [String] = []
    var anchorName: String { site.anchor }
    var requirementSignatures: Set<String> { Set(requirements.map { $0.site.label }) }
    var enumCases: Set<String> = []
    var requirements: [(name: String, site: DesignSite)] = []
    var requirementNames: Set<String> { Set(requirements.map(\.name)) }
    var methods: [String: DesignSite] = [:]
    var overrides: [(signature: String, site: DesignSite, failure: DesignSite)] = []
    var exposedProperties: [DesignSite] = []
    var dependencies: [(type: String, site: DesignSite)] = []
    var responsibilities: [String: [DesignSite]] = [:]
}

private struct DesignExtension {
    let target: String
    let inherited: [String]
    let implemented: [String]
}

private func signature(_ name: String, _ parameters: FunctionParameterListSyntax) -> String {
    name + "(" + parameters.map {
        "\($0.firstName.text):\($0.type.tokens(viewMode: .sourceAccurate).map(\.text).joined())"
    }.joined(separator: ", ") + ")"
}

private func functionSignature(_ function: FunctionDeclSyntax) -> String {
    signature(function.name.text, function.signature.parameterClause.parameters)
}

private func protocolFunctionSignature(_ function: FunctionDeclSyntax) -> String {
    let effects = function.signature.effectSpecifiers?.tokens(viewMode: .sourceAccurate).map(\.text).joined() ?? ""
    let result = function.signature.returnClause?.type.tokens(viewMode: .sourceAccurate).map(\.text).joined() ?? "Void"
    let generic = function.genericParameterClause?.tokens(viewMode: .sourceAccurate).map(\.text).joined() ?? ""
    let constraints = function.genericWhereClause?.tokens(viewMode: .sourceAccurate).map(\.text).joined() ?? ""
    let typeMember = function.modifiers.contains { ["static", "class"].contains($0.name.text) }
    return (typeMember ? "static " : "") + functionSignature(function) + generic
        + (effects.isEmpty ? "" : " " + effects) + " → " + result
        + (constraints.isEmpty ? "" : " " + constraints)
}

private struct DesignClient {
    let type: String
    let site: DesignSite
    var members: [String: DesignSite] = [:]
    var switches: [(site: DesignSite, cases: Set<String>)] = []
}

private func simpleType(_ type: TypeSyntax?) -> String? {
    guard let name = type?.as(IdentifierTypeSyntax.self), name.genericArgumentClause == nil else { return nil }
    return name.name.text
}

private final class DesignVisitor: SyntaxVisitor {
    private let file: DesignFile
    var types: [DesignType] = []
    var clients: [DesignClient] = []
    var extensions: [DesignExtension] = []

    init(file: DesignFile) {
        self.file = file
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        inspect(node, name: node.name.text, form: .classType, members: node.memberBlock.members,
                parent: simpleType(node.inheritanceClause?.inheritedTypes.first?.type),
                inherited: inheritedNames(node.inheritanceClause))
        return .visitChildren
    }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        inspect(node, name: node.name.text, form: .structure, members: node.memberBlock.members,
                inherited: inheritedNames(node.inheritanceClause))
        return .visitChildren
    }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        inspect(node, name: node.name.text, form: .actor, members: node.memberBlock.members,
                inherited: inheritedNames(node.inheritanceClause))
        return .visitChildren
    }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        inspect(node, name: node.name.text, form: .enumeration, members: node.memberBlock.members,
                inherited: inheritedNames(node.inheritanceClause))
        return .visitChildren
    }
    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        inspect(node, name: node.name.text, form: .protocolType, members: node.memberBlock.members,
                inherited: inheritedNames(node.inheritanceClause))
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard !node.hasError, let target = simpleType(node.extendedType) else { return .visitChildren }
        let implemented = node.genericWhereClause == nil ? node.memberBlock.members.flatMap { member -> [String] in
            if let method = member.decl.as(FunctionDeclSyntax.self), method.body != nil,
               !method.modifiers.contains(where: { ["private", "fileprivate"].contains($0.name.text) }) {
                return [protocolFunctionSignature(method)]
            }
            if let variable = member.decl.as(VariableDeclSyntax.self),
               !variable.modifiers.contains(where: { ["private", "fileprivate"].contains($0.name.text) && $0.detail == nil }) {
                return variable.bindings.flatMap { binding -> [String] in
                    guard binding.accessorBlock != nil, let property = propertySignature(binding, variable: variable) else { return [] }
                    let writable = hasSetter(binding) && !variable.modifiers.contains { $0.detail?.detail.text == "set" }
                    return writable ? [property + " { get }", property + " { get set }"] : [property + " { get }"]
                }
            }
            return []
        } : []
        extensions.append(DesignExtension(target: target, inherited: inheritedNames(node.inheritanceClause), implemented: implemented))
        return .visitChildren
    }

    private func inheritedNames(_ clause: InheritanceClauseSyntax?) -> [String] {
        clause?.inheritedTypes.compactMap { simpleType($0.type) } ?? []
    }

    private func hasSetter(_ binding: PatternBindingSyntax) -> Bool {
        binding.accessorBlock?.accessors.as(AccessorDeclListSyntax.self)?.contains { $0.accessorSpecifier.text == "set" } == true
    }

    private func propertySignature(_ binding: PatternBindingSyntax, variable: VariableDeclSyntax) -> String? {
        guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
              let type = binding.typeAnnotation?.type else { return nil }
        let typeMember = variable.modifiers.contains { ["static", "class"].contains($0.name.text) }
        return (typeMember ? "static " : "") + name + ": " + type.tokens(viewMode: .sourceAccurate).map(\.text).joined()
    }

    private func inspect(_ node: some SyntaxProtocol, name: String, form: DesignType.Form,
                         members: MemberBlockItemListSyntax, parent: String? = nil, inherited: [String]) {
        guard !name.isEmpty, !node.hasError else { return }
        let topLevel = node.parent?.is(CodeBlockItemSyntax.self) == true &&
            node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true
        var type = DesignType(name: name, form: form, site: file.site(node, name), topLevel: topLevel, parent: parent, inherited: inherited)
        let api = DesignBodyVisitor(file: file, parameters: [:])
        for member in members {
            let declaration = member.decl
            if let function = declaration.as(FunctionDeclSyntax.self) {
                let signature = functionSignature(function)
                if form == .protocolType {
                    type.requirements.append((function.name.text, file.site(function, protocolFunctionSignature(function))))
                } else {
                    let site = file.site(function, signature)
                    type.methods[signature] = site
                    if function.modifiers.contains(where: { $0.name.text == "override" }),
                       let first = function.body?.statements.first?.item.as(FunctionCallExprSyntax.self),
                       let failure = failureCall(first.calledExpression) {
                        type.overrides.append((signature, site, file.site(first, failure)))
                    }
                }
                if let body = function.body { api.walk(body) }
            } else if let variable = declaration.as(VariableDeclSyntax.self) {
                inspect(variable, in: &type)
                api.walk(variable)
            } else if let initializer = declaration.as(InitializerDeclSyntax.self) {
                if form == .protocolType {
                    type.requirements.append(("init", file.site(initializer, "init")))
                }
                if let body = initializer.body { api.walk(body) }
            } else if let subscriptDecl = declaration.as(SubscriptDeclSyntax.self), form == .protocolType {
                type.requirements.append(("subscript", file.site(subscriptDecl, "subscript")))
            } else if let associated = declaration.as(AssociatedTypeDeclSyntax.self), form == .protocolType {
                type.requirements.append((associated.name.text, file.site(associated, associated.name.text)))
            } else if let cases = declaration.as(EnumCaseDeclSyntax.self) {
                type.enumCases.formUnion(cases.elements.map { $0.name.text })
            }
        }
        type.responsibilities = api.responsibilities
        types.append(type)
    }

    private func inspect(_ variable: VariableDeclSyntax, in type: inout DesignType) {
        let access = variable.modifiers.filter { ["public", "open"].contains($0.name.text) && $0.detail == nil }
        let restrictedSetter = variable.modifiers.contains { $0.detail?.detail.text == "set" }
        for binding in variable.bindings {
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
            let site = file.site(binding, name)
            if type.form == .protocolType {
                let property = propertySignature(binding, variable: variable) ?? name
                let label = property + (hasSetter(binding) ? " { get set }" : " { get }")
                type.requirements.append((name, file.site(binding, label)))
            } else if !access.isEmpty, !restrictedSetter, variable.bindingSpecifier.text == "var",
                      variable.attributes.isEmpty {
                let isShared = variable.modifiers.contains { $0.name.text == "static" }
                let observers = binding.accessorBlock?.accessors.as(AccessorDeclListSyntax.self)?.map { $0.accessorSpecifier.text } ?? []
                let hasObservers = !observers.isEmpty && observers.allSatisfy { ["willSet", "didSet"].contains($0) }
                if hasObservers || (isShared && binding.accessorBlock == nil) {
                    let risk = hasObservers ? "write observers (\(observers.joined(separator: ", ")))" : "shared static storage"
                    let callback = isClosure(binding.typeAnnotation?.type)
                        || binding.initializer?.value.is(ClosureExprSyntax.self) == true
                    let role = callback ? " on a configurable callback" : ""
                    let context = risk + role + " (\(access[access.startIndex].name.text) access)"
                    type.exposedProperties.append(file.site(binding, name, context: context))
                }
            }
            if binding.accessorBlock == nil, let declared = simpleType(binding.typeAnnotation?.type),
               let call = binding.initializer?.value.as(FunctionCallExprSyntax.self),
               call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == declared {
                type.dependencies.append((declared, site))
            }
        }
    }

    private func isClosure(_ type: TypeSyntax?) -> Bool {
        guard let type else { return false }
        if type.is(FunctionTypeSyntax.self) { return true }
        if let optional = type.as(OptionalTypeSyntax.self) { return isClosure(optional.wrappedType) }
        if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return isClosure(optional.wrappedType) }
        if let attributed = type.as(AttributedTypeSyntax.self) { return isClosure(attributed.baseType) }
        if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1 {
            return isClosure(tuple.elements.first?.type)
        }
        return false
    }

    private func failureCall(_ expression: ExprSyntax) -> String? {
        let name: String?
        if let member = expression.as(MemberAccessExprSyntax.self),
           member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "Swift" {
            name = member.declName.baseName.text
        } else {
            name = expression.as(DeclReferenceExprSyntax.self)?.baseName.text
        }
        guard let name, ["fatalError", "preconditionFailure"].contains(name) else { return nil }
        return name
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        collectClients(node.signature.parameterClause.parameters, body: node.body)
        return .visitChildren
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        collectClients(node.signature.parameterClause.parameters, body: node.body)
        return .visitChildren
    }

    private func collectClients(_ parameters: FunctionParameterListSyntax, body: CodeBlockSyntax?) {
        guard let body, !body.hasError else { return }
        var bindings: [String: DesignClient] = [:]
        for parameter in parameters {
            let name = (parameter.secondName ?? parameter.firstName).text
            let annotation = parameter.type.as(SomeOrAnyTypeSyntax.self)?.constraint ?? parameter.type
            if name != "_", let type = simpleType(annotation) {
                bindings[name] = DesignClient(type: type, site: file.site(parameter, name, through: body))
            }
        }
        guard !bindings.isEmpty else { return }
        let visitor = DesignBodyVisitor(file: file, parameters: bindings)
        visitor.walk(body)
        let resolved = visitor.parameters.filter { !visitor.shadowed.contains($0.key) }.values
        clients.append(contentsOf: resolved.sorted { $0.site.offset < $1.site.offset })
    }
}

private final class DesignBodyVisitor: SyntaxVisitor {
    private static let apiFamilies: [String: String] = [
        "URLSession": "networking", "URLRequest": "networking", "NWConnection": "networking",
        "UserDefaults": "persistence", "FileManager": "persistence", "NSManagedObjectContext": "persistence",
        "UIView": "presentation", "NSView": "presentation", "UIViewController": "presentation",
        "JSONEncoder": "serialization", "JSONDecoder": "serialization", "PropertyListEncoder": "serialization"
    ]

    private let file: DesignFile
    var parameters: [String: DesignClient]
    var shadowed: Set<String> = []
    var responsibilities: [String: [DesignSite]] = [:]
    private var recordedAPIs: Set<String> = []

    init(file: DesignFile, parameters: [String: DesignClient]) {
        self.file = file
        self.parameters = parameters
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        parameters.isEmpty ? .visitChildren : .skipChildren
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        if parameters[node.identifier.text] != nil { shadowed.insert(node.identifier.text) }
        return .visitChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        recordAPI(node, name: node.name.text)
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let reference = node.calledExpression.as(DeclReferenceExprSyntax.self) {
            recordAPI(reference, name: reference.baseName.text)
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if let base = node.base?.as(DeclReferenceExprSyntax.self) {
            let name = base.baseName.text
            recordAPI(base, name: name)
            let member = node.declName.baseName.text
            if ["Foundation", "UIKit", "AppKit", "Network", "CoreData"].contains(name) {
                recordAPI(node.declName, name: member)
            }
            if parameters[name] != nil, parameters[name]?.members[member] == nil {
                parameters[name]?.members[member] = file.site(node, member)
            }
        }
        return .visitChildren
    }

    override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
        guard let name = node.subject.as(DeclReferenceExprSyntax.self)?.baseName.text,
              let client = parameters[name] else { return .visitChildren }
        let cases = node.cases.compactMap { $0.as(SwitchCaseSyntax.self)?.label.as(SwitchCaseLabelSyntax.self) }
        let names = cases.flatMap { label in label.caseItems.compactMap { item -> String? in
            // Swift can represent a case pattern as a call when it binds associated values.
            let prefix = Array(item.pattern.tokens(viewMode: .sourceAccurate).prefix(3)).map(\.text)
            if prefix.count >= 2, prefix[0] == "." { return prefix[1] }
            if prefix.count == 3, prefix[0] == client.type, prefix[1] == "." { return prefix[2] }
            return nil
        } }
        parameters[name]?.switches.append((file.site(node, "switch \(name)", anchorSuffix: "#\(client.switches.count + 1)"), Set(names)))
        return .visitChildren
    }

    private func recordAPI(_ node: some SyntaxProtocol, name: String) {
        if let family = Self.apiFamilies[name], recordedAPIs.insert(name).inserted {
            responsibilities[family, default: []].append(file.site(node, name))
        }
    }
}
