import Foundation

public struct TOMLManagedEntry: Equatable, Sendable {
  public let command: String?
  public let args: [String]?
  public let rawBlock: String
  public let hasExtraKeys: Bool
  public let isInlineUnderParent: Bool

  public init(
    command: String?,
    args: [String]?,
    rawBlock: String,
    hasExtraKeys: Bool,
    isInlineUnderParent: Bool = false
  ) {
    self.command = command
    self.args = args
    self.rawBlock = rawBlock
    self.hasExtraKeys = hasExtraKeys
    self.isInlineUnderParent = isInlineUnderParent
  }
}

public struct TOMLInspectResult: Equatable, Sendable {
  public let entry: TOMLManagedEntry?
  public let isConfigured: Bool
  public let hasConflict: Bool
  public let conflictReason: String?

  public init(
    entry: TOMLManagedEntry?,
    isConfigured: Bool,
    hasConflict: Bool,
    conflictReason: String?
  ) {
    self.entry = entry
    self.isConfigured = isConfigured
    self.hasConflict = hasConflict
    self.conflictReason = conflictReason
  }
}

public struct TOMLInstallEditResult: Equatable, Sendable {
  public let updatedContent: String
  public let previousEntryTOML: String?
  public let changed: Bool
  public let redactedDiff: String

  public init(
    updatedContent: String,
    previousEntryTOML: String?,
    changed: Bool,
    redactedDiff: String
  ) {
    self.updatedContent = updatedContent
    self.previousEntryTOML = previousEntryTOML
    self.changed = changed
    self.redactedDiff = redactedDiff
  }
}

public struct TOMLUndoEditResult: Equatable, Sendable {
  public let updatedContent: String
  public let changed: Bool
  public let restoredPreviousEntry: Bool

  public init(updatedContent: String, changed: Bool, restoredPreviousEntry: Bool) {
    self.updatedContent = updatedContent
    self.changed = changed
    self.restoredPreviousEntry = restoredPreviousEntry
  }
}

public struct TOMLConfigEditor: Sendable {
  public init() {}

  public func validateSyntax(_ content: String) throws {
    _ = try TOMLScanner.parseDocument(content)
  }

  public func canonicalBlock(command: String, args: [String]) -> String {
    let encodedCommand = TOMLValueDecoder.encodeBasicString(command)
    let encodedArgs = args.map(TOMLValueDecoder.encodeBasicString).joined(separator: ", ")
    return "[mcp_servers.mac-relay]\ncommand = \(encodedCommand)\nargs = [\(encodedArgs)]"
  }

  public func inspect(
    _ content: String,
    expectedCommand: String,
    expectedArgs: [String]
  ) throws -> TOMLInspectResult {
    let doc = try TOMLScanner.parseDocument(content)
    let found = extractManagedEntry(from: doc)
    guard let entry = found.entry else {
      return TOMLInspectResult(
        entry: nil, isConfigured: false, hasConflict: false, conflictReason: nil)
    }

    if entry.command == expectedCommand && entry.args == expectedArgs && !entry.hasExtraKeys {
      return TOMLInspectResult(
        entry: entry, isConfigured: true, hasConflict: false, conflictReason: nil)
    }

    let reason: String
    if entry.command != expectedCommand {
      reason = "Existing [mcp_servers.mac-relay] points to a different command."
    } else if entry.args != expectedArgs {
      reason = "Existing [mcp_servers.mac-relay] uses different arguments."
    } else {
      reason = "Existing [mcp_servers.mac-relay] contains extra or overriding configuration."
    }
    return TOMLInspectResult(
      entry: entry, isConfigured: false, hasConflict: true, conflictReason: reason)
  }

  public func applyInstall(
    to content: String,
    command: String,
    args: [String],
    replaceExisting: Bool
  ) throws -> TOMLInstallEditResult {
    let doc = try TOMLScanner.parseDocument(content)
    let block = canonicalBlock(command: command, args: args)
    let found = extractManagedEntry(from: doc)

    if let entry = found.entry {
      let inspection = try inspect(content, expectedCommand: command, expectedArgs: args)
      if inspection.isConfigured {
        return TOMLInstallEditResult(
          updatedContent: content,
          previousEntryTOML: nil,
          changed: false,
          redactedDiff: "# No changes required; [mcp_servers.mac-relay] is already configured."
        )
      }
      guard replaceExisting else {
        throw HarnessInstallerError.conflictingEntry(
          inspection.conflictReason ?? "Existing [mcp_servers.mac-relay] entry differs."
        )
      }

      var updatedLines: [String]
      if entry.isInlineUnderParent {
        updatedLines = removeRanges(in: doc.lines, ranges: found.ranges)
        if !updatedLines.isEmpty { updatedLines.append("") }
        updatedLines.append(contentsOf: block.components(separatedBy: "\n"))
      } else {
        updatedLines = replaceRanges(
          in: doc.lines, ranges: found.ranges, replacement: block.components(separatedBy: "\n"))
      }
      let updated = serialize(
        lines: updatedLines, lineEnding: doc.lineEnding, ensureTrailingNewline: true)
      let diff = formatRedactedDiff(removed: entry.rawBlock, added: block)
      return TOMLInstallEditResult(
        updatedContent: updated,
        previousEntryTOML: entry.rawBlock,
        changed: true,
        redactedDiff: diff
      )
    }

    var newLines = doc.lines
    while newLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      newLines.removeLast()
    }
    if !newLines.isEmpty {
      newLines.append("")
    }
    newLines.append(contentsOf: block.components(separatedBy: "\n"))
    let updated = serialize(
      lines: newLines, lineEnding: doc.lineEnding, ensureTrailingNewline: true)
    return TOMLInstallEditResult(
      updatedContent: updated,
      previousEntryTOML: nil,
      changed: true,
      redactedDiff: formatRedactedDiff(removed: nil, added: block)
    )
  }

  public func applyUndo(
    to content: String,
    command: String,
    args: [String],
    previousBlock: String?
  ) throws -> TOMLUndoEditResult {
    let doc = try TOMLScanner.parseDocument(content)
    let found = extractManagedEntry(from: doc)

    if let previousBlock {
      if let entry = found.entry, entry.rawBlock == previousBlock {
        return TOMLUndoEditResult(
          updatedContent: content, changed: false, restoredPreviousEntry: false)
      }
      if let entry = found.entry {
        guard entry.command == command && entry.args == args && !entry.hasExtraKeys else {
          throw HarnessInstallerError.conflictingEntry(
            "Current [mcp_servers.mac-relay] was modified externally; refusing to overwrite on undo."
          )
        }
        let trimmedPrev = TOMLScanner.trimLeadingSpaces(previousBlock)
        let updatedLines: [String]
        if !trimmedPrev.hasPrefix("[") {
          var withoutManaged = removeRanges(in: doc.lines, ranges: found.ranges)
          if let parentSection = doc.sections.first(where: { $0.headerPath == ["mcp_servers"] }) {
            let insertAt = min(parentSection.startLine + 1, withoutManaged.count)
            withoutManaged.insert(
              contentsOf: previousBlock.components(separatedBy: "\n"), at: insertAt)
          } else {
            if !withoutManaged.isEmpty { withoutManaged.append("") }
            withoutManaged.append("[mcp_servers]")
            withoutManaged.append(contentsOf: previousBlock.components(separatedBy: "\n"))
          }
          updatedLines = withoutManaged
        } else {
          let replacement = previousBlock.components(separatedBy: "\n")
          updatedLines = replaceRanges(
            in: doc.lines, ranges: found.ranges, replacement: replacement)
        }
        let updated = serialize(
          lines: updatedLines,
          lineEnding: doc.lineEnding,
          ensureTrailingNewline: doc.hadTrailingNewline || !updatedLines.isEmpty
        )
        return TOMLUndoEditResult(
          updatedContent: updated, changed: true, restoredPreviousEntry: true)
      }

      var newLines = doc.lines
      if !newLines.isEmpty && newLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == false {
        newLines.append("")
      }
      newLines.append(contentsOf: previousBlock.components(separatedBy: "\n"))
      let updated = serialize(
        lines: newLines, lineEnding: doc.lineEnding, ensureTrailingNewline: true)
      return TOMLUndoEditResult(updatedContent: updated, changed: true, restoredPreviousEntry: true)
    }

    guard let entry = found.entry else {
      return TOMLUndoEditResult(
        updatedContent: content, changed: false, restoredPreviousEntry: false)
    }
    guard entry.command == command && entry.args == args && !entry.hasExtraKeys else {
      throw HarnessInstallerError.conflictingEntry(
        "Current [mcp_servers.mac-relay] was modified externally; refusing to remove on undo."
      )
    }

    let updatedLines = removeRanges(in: doc.lines, ranges: found.ranges)
    let updated = serialize(
      lines: updatedLines,
      lineEnding: doc.lineEnding,
      ensureTrailingNewline: updatedLines.isEmpty ? false : (doc.hadTrailingNewline || true)
    )
    return TOMLUndoEditResult(updatedContent: updated, changed: true, restoredPreviousEntry: false)
  }

  private func extractManagedEntry(from doc: TOMLDocument) -> (
    entry: TOMLManagedEntry?, ranges: [ClosedRange<Int>]
  ) {
    var ranges: [ClosedRange<Int>] = []
    var command: String?
    var args: [String]?
    var hasExtraKeys = false

    var isInlineUnderParent = false

    for section in doc.sections {
      if let path = section.headerPath,
        path.count >= 2 && path[0] == "mcp_servers" && path[1] == "mac-relay"
      {
        let lastKVLine = section.keyValues.map(\.endLineIndex).max() ?? section.startLine
        let endLine = max(section.startLine, lastKVLine)
        ranges.append(section.startLine...endLine)

        if path.count > 2 {
          hasExtraKeys = true
          continue
        }
        for kv in section.keyValues {
          if kv.path == ["command"] {
            command = TOMLValueDecoder.decodeStringValue(kv.rawValue)
          } else if kv.path == ["args"] {
            args = TOMLValueDecoder.decodeStringArray(kv.rawValue)
          } else {
            hasExtraKeys = true
          }
        }
      } else if section.headerPath == ["mcp_servers"] {
        for kv in section.keyValues where kv.path.first == "mac-relay" {
          isInlineUnderParent = true
          ranges.append(kv.lineIndex...kv.endLineIndex)
          if kv.path.count == 1, let table = TOMLValueDecoder.decodeInlineTable(kv.rawValue) {
            command = table["command"].flatMap(TOMLValueDecoder.decodeStringValue)
            args = table["args"].flatMap(TOMLValueDecoder.decodeStringArray)
            let extra = Set(table.keys).subtracting(["command", "args"])
            if !extra.isEmpty { hasExtraKeys = true }
          } else if kv.path == ["mac-relay", "command"] {
            command = TOMLValueDecoder.decodeStringValue(kv.rawValue)
          } else if kv.path == ["mac-relay", "args"] {
            args = TOMLValueDecoder.decodeStringArray(kv.rawValue)
          } else {
            hasExtraKeys = true
          }
        }
      } else if section.headerPath == nil {
        for kv in section.keyValues
        where kv.path.count >= 2 && kv.path[0] == "mcp_servers" && kv.path[1] == "mac-relay" {
          ranges.append(kv.lineIndex...kv.endLineIndex)
          if kv.path == ["mcp_servers", "mac-relay", "command"] {
            command = TOMLValueDecoder.decodeStringValue(kv.rawValue)
          } else if kv.path == ["mcp_servers", "mac-relay", "args"] {
            args = TOMLValueDecoder.decodeStringArray(kv.rawValue)
          } else {
            hasExtraKeys = true
          }
        }
      }
    }

    guard !ranges.isEmpty else { return (nil, []) }
    let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
    let rawLines = sorted.flatMap { Array(doc.lines[$0]) }
    let rawBlock = rawLines.joined(separator: "\n")
    return (
      TOMLManagedEntry(
        command: command,
        args: args,
        rawBlock: rawBlock,
        hasExtraKeys: hasExtraKeys,
        isInlineUnderParent: isInlineUnderParent
      ),
      sorted
    )
  }

  private func replaceRanges(in lines: [String], ranges: [ClosedRange<Int>], replacement: [String])
    -> [String]
  {
    guard let first = ranges.first else { return lines }
    var result: [String] = []
    var inserted = false
    var index = 0
    while index < lines.count {
      if let matched = ranges.first(where: { $0.contains(index) }) {
        if !inserted && matched == first {
          result.append(contentsOf: replacement)
          inserted = true
        }
        index = matched.upperBound + 1
      } else {
        result.append(lines[index])
        index += 1
      }
    }
    return result
  }

  private func removeRanges(in lines: [String], ranges: [ClosedRange<Int>]) -> [String] {
    var result: [String] = []
    var index = 0
    while index < lines.count {
      if let matched = ranges.first(where: { $0.contains(index) }) {
        if result.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
          result.removeLast()
        }
        index = matched.upperBound + 1
      } else {
        result.append(lines[index])
        index += 1
      }
    }
    if ranges.first?.lowerBound == 0 {
      while result.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
        result.removeFirst()
      }
    }
    while result.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
      result.removeLast()
    }
    return result
  }

  private func serialize(lines: [String], lineEnding: String, ensureTrailingNewline: Bool) -> String
  {
    guard !lines.isEmpty else { return "" }
    let body = lines.joined(separator: lineEnding)
    return ensureTrailingNewline ? body + lineEnding : body
  }

  private func formatRedactedDiff(removed: String?, added: String?) -> String {
    var out: [String] = []
    if let removed {
      for line in redactTOMLBlock(removed).components(separatedBy: "\n") {
        out.append("- \(line)")
      }
    }
    if let added {
      for line in added.components(separatedBy: "\n") {
        out.append("+ \(line)")
      }
    }
    return out.joined(separator: "\n")
  }

  private func redactTOMLBlock(_ raw: String) -> String {
    var inEnv = false
    return raw.components(separatedBy: "\n").map { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("[") {
        inEnv = trimmed.contains(".env]")
        return line
      }
      if inEnv || trimmed.hasPrefix("token") || trimmed.hasPrefix("secret")
        || trimmed.hasPrefix("api_key")
      {
        if let eq = line.firstIndex(of: "=") {
          return String(line[...eq]) + " \"<redacted>\""
        }
      }
      return line
    }.joined(separator: "\n")
  }
}
