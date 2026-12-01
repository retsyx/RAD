import Foundation

/// An explicit, stable-part assignment. A nil color selects the opaque neutral finish.
struct CADPartColorChange: Codable, Sendable, Equatable {
    var partID: String
    var color: PartColor?
}

/// A color picker choice for its target parts. A nil channel keeps each
/// target part's current value, so differently colored parts can share a
/// new opacity and keep their hues, or the reverse.
struct PartColorChoice: Equatable {
    /// The new hue; its alpha is ignored.
    var hue: PartColor?
    /// The new opacity, from 0 (transparent) to 1 (opaque).
    var opacity: Double?

    var isValid: Bool {
        hue?.isValid != false && opacity.map { $0.isFinite && (0...1).contains($0) } != false
    }

    func applied(to color: PartColor) -> PartColor {
        PartColor(red: hue?.red ?? color.red, green: hue?.green ?? color.green, blue: hue?.blue ?? color.blue,
                  alpha: opacity ?? color.alpha)
    }
}

/// The hue and opacity that all of a color picker's target parts share.
struct PartColorSelection: Equatable {
    /// The shared hue at full opacity, or nil when the targets differ.
    var hue: PartColor?
    /// The shared opacity, or nil when the targets differ.
    var opacity: Double?

    init(hue: PartColor? = nil, opacity: Double? = nil) {
        self.hue = hue
        self.opacity = opacity
    }

    init(_ colors: [PartColor]) {
        let hues = Set(colors.map(\.opaque)), opacities = Set(colors.map(\.alpha))
        hue = hues.count == 1 ? hues.first : nil
        opacity = opacities.count == 1 ? opacities.first : nil
    }
}

enum PartColorState {
    static let defaultFinish = PartColor(red: 0.70, green: 0.75, blue: 0.80)

    /// Resolve the current finish for each physical part. Build values supply
    /// colors when there is no saved current value for that stable identity.
    static func resolved(in nodes: [PartNode], overrides: [String: PartColor]) -> [String: PartColor] {
        var result: [String: PartColor] = [:]
        for node in nodes.flatMap(\.flattened) where !node.solidIndices.isEmpty {
            if let color = node.color, color.isValid { result[node.id] = color }
            if let color = overrides[node.id], color.isValid { result[node.id] = color }
        }
        return result
    }

    static func solidColors(in nodes: [PartNode], overrides: [String: PartColor]) -> [Int: PartColor] {
        let colors = resolved(in: nodes, overrides: overrides)
        var result: [Int: PartColor] = [:]
        for node in nodes.flatMap(\.flattened) {
            guard let color = colors[node.id] else { continue }
            for solid in node.solidIndices { result[solid] = color }
        }
        return result
    }

    /// Validate the complete batch before changing anything. Folder targets expand
    /// to their physical owners; overlapping targets must request the same finish.
    static func normalized(changes: [CADPartColorChange], in nodes: [PartNode]) throws -> [CADPartColorChange] {
        guard changes.count <= 4_096 else { throw RADError.message("Change at most 4,096 part colors at once.") }
        let flattened = nodes.flatMap(\.flattened)
        var byID: [String: PartNode] = [:]
        for node in flattened {
            guard byID.updateValue(node, forKey: node.id) == nil else {
                throw RADError.message("The design contains duplicate part identities.")
            }
        }
        var result: [String: CADPartColorChange] = [:]
        var targets = Set<String>()
        for change in changes {
            guard change.color?.isValid != false else {
                throw RADError.message("Part colors must have finite sRGB and alpha components between 0 and 1.")
            }
            guard targets.insert(change.partID).inserted else {
                throw RADError.message("Choose each part or folder only once in a color change.")
            }
            guard let node = byID[change.partID] else {
                throw RADError.message("The color target ‘\(change.partID)’ is not part of this design.")
            }
            let physical = node.flattened.filter { !$0.solidIndices.isEmpty }
            guard !physical.isEmpty else { throw RADError.message("The color target ‘\(change.partID)’ contains no physical parts.") }
            for part in physical {
                let expanded = CADPartColorChange(partID: part.id, color: change.color)
                if let previous = result[part.id],
                   (previous.color ?? defaultFinish) != (expanded.color ?? defaultFinish) {
                    throw RADError.message("Overlapping color targets assign different colors to ‘\(part.id)’.")
                }
                result[part.id] = expanded
            }
        }
        return result.values.sorted { $0.partID < $1.partID }
    }

    static func applying(changes: [CADPartColorChange], to overrides: [String: PartColor],
                         in nodes: [PartNode]) throws -> [String: PartColor] {
        try applyingPhysical(changes: normalized(changes: changes, in: nodes), to: overrides, in: nodes)
    }

    /// A staged patch already addresses individual physical owners. A folder
    /// can own solids too, so expanding these IDs again would recolor children.
    static func applyingPhysical(changes: [CADPartColorChange], to colors: [String: PartColor],
                                 in nodes: [PartNode]) throws -> [String: PartColor] {
        guard changes.count <= 4_096 else { throw RADError.message("Change at most 4,096 part colors at once.") }
        let ids = Set(nodes.flatMap(\.flattened).filter { !$0.solidIndices.isEmpty }.map(\.id))
        var seen = Set<String>()
        for change in changes {
            guard ids.contains(change.partID), seen.insert(change.partID).inserted else {
                throw RADError.message("Color changes must address distinct physical parts in this design.")
            }
            guard change.color?.isValid != false else {
                throw RADError.message("Part colors must have finite sRGB and alpha components between 0 and 1.")
            }
        }
        var result = colors.filter { ids.contains($0.key) && $0.value.isValid }
        for change in changes { result[change.partID] = change.color ?? defaultFinish }
        return result
    }

    /// Staged metadata describes current colors without changing saved
    /// hierarchy or the original build-provided values in document state.
    static func nodesWithCurrentColors(_ nodes: [PartNode], stored: [String: PartColor]) -> [PartNode] {
        let colors = resolved(in: nodes, overrides: stored)
        func copy(_ nodes: [PartNode]) -> [PartNode] {
            nodes.map { node in
                var result = node
                result.color = node.solidIndices.isEmpty ? nil : colors[node.id] ?? defaultFinish
                result.children = node.children.map(copy)
                return result
            }
        }
        return copy(nodes)
    }

}
