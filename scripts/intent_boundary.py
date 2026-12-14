"""Detect direct dependencies on natural-language decisions in macOS executors."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1] / "Orvlet"
RULES = [
    (r"\b(?:request_evidence|durationEvidence|scopeEvidence|newPlayerQuote|operationQuote|requestQuote|futureQuote)\b",
     "Use typed parameters and host bindings instead of requiring a quotation."),
    (r"\b(?:currentRequest|userRequest|humanRequest|userInput|utterance|userInstruction)\s*"
     r"(?:\.\s*(?:lowercased|uppercased)\(\)\s*)?\.\s*(?:contains|hasPrefix|hasSuffix|range|firstMatch|matches|localizedCaseInsensitiveContains)\s*\(",
     "Pass the utterance to the model. Compare only explicit resource identifiers and data."),
    (r"\b(?:quickMediaTasks|mediaTasks|players|musicSessions)\s*\.\s*first\s*(?:\(\s*where\s*:\s*)?\{\s*\$0\.playing\s*\}",
     "A playing object is context. Require its selected handle before acting."),
]
EXECUTOR = (r"\b(?:currentRequest|userRequest|humanRequest|userInput|userInstruction|utterance)\b|\bmodel\s*\.\s*command\b",
            "Executors consume typed tool inputs. Keep raw command history in the conversation owner.")


def violations(path, source):
    rules = RULES + ([EXECUTOR] if path.is_relative_to(ROOT / "Agent/Execution") else [])
    for pattern, message in rules:
        for match in re.finditer(pattern, source):
            line = source.count("\n", 0, match.start()) + 1
            yield f"{path}:{line}: {message}"


def main():
    probe = ROOT / "Agent/Execution/Probe.swift"
    for example in ['guard currentRequest.contains(value) else { return }', 'let raw = model.command',
                    'let chosen = players.first(where: { $0.playing })', 'input["request_evidence"]']:
        if not list(violations(probe, example)):
            raise RuntimeError("Missing intent boundary check for " + example)
    if list(violations(probe, "guard handles.contains(id), durationRange.contains(seconds) else { return }")):
        raise RuntimeError("Resource and range validation must remain available")
    errors = [error for path in sorted(ROOT.rglob("*.swift"))
              for error in violations(path, path.read_text(encoding="utf-8"))]
    if errors:
        raise SystemExit("\n".join(errors))
    print("PASS: macOS intent boundaries")


if __name__ == "__main__":
    main()
