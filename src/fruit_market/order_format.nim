## Native standing-order format, independent of game rules and the seat observation.
import std/strutils

const
  OriginalOrderFormat* = """OUTPUT FORMAT: reply with ONLY one JSON object, nothing else — no
analysis, no explanation, no markdown fences, no text before or after the
object. Your reply must begin with the character { and end with }."""
  ShortOrderFormatV1* = "Return one compact JSON object. Omit unused fields. Optional say is for spectators; " &
    "use notes only for a short reminder for next round. Skip explanations."

proc shortOrderSystemV1*(system: string): string =
  ## Reformat archived native decisions without rerunning or upgrading the game engine.
  if not system.endsWith("\n\n" & OriginalOrderFormat):
    raise newException(ValueError, "unrecognized native Fruit Market format instruction")
  system[0 ..< system.len - OriginalOrderFormat.len] & ShortOrderFormatV1

when isMainModule:
  import std/json
  let turn = parseJson(stdin.readAll())
  echo %*[{"role": "system", "content": shortOrderSystemV1(turn["system"].getStr)},
          {"role": "user", "content": turn["user"].getStr}]
