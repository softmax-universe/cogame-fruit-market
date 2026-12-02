## Dedicated Fruit Market cooperation study exporter (reproduces fruit-market-v3).
## Emits strict 8-key metta_training.language.dataset.Example JSONL + metadata.jsonl,
## split_metadata.json, and manifest.json with per-split 16-pair (focalRank, partnerRank)
## balance keyed to allocation-roster.csv (heldout allocations strictly excluded).
##
## Usage:
##   export_coop_study --output=DIR --roster=CSV
##     --teacher=homesteader_mirror|homesteader_offer_on|homesteader_offer_off|homesteader_value_aware
##     --seeds=1,2,... [--variant=concentric-rivers] [--prompt-variant=mixed] [--prompt-seed=0]
##     [--partners=ignoring,rare_joiner_1v6,productive_canonical_1v6,productive_1for1_1v6]
##     [--heldout-partners=productive_1for3_1v6,productive_1for6_1v6,greedy_1for3,greedy_1for6,mirror]

import std/[algorithm, json, os, osproc, sequtils, sets, strutils, tables]
import crunchy/sha256
import fruit_market/[sim_types, sim_config, sim_state, scripted, sim, llm, prompts]

const
  OperatorPrompt = "Maximize your own score by farming, trading, and eating fruit you crave."
  Variants = ["open-market", "concentric-rivers", "deep-rivers", "lean-harvest"]

type
  RosterEntry = object
    split, assignmentSha256: string

  TeacherKind = enum
    tkOfferOff = "homesteader_offer_off"
    tkOfferOn = "homesteader_offer_on"
    tkMirror = "homesteader_mirror"
    tkValueAware = "homesteader_value_aware"

  PartnerKind = enum
    pkIgnoring = "ignoring"
    pkRareJoiner1v6 = "rare_joiner_1v6"
    pkProdCanonical1v6 = "productive_canonical_1v6"
    pkProd1For1_1v6 = "productive_1for1_1v6"

proc sha256Hex(text: string): string =
  let digest = sha256(text)
  result = newStringOfCap(digest.len * 2)
  for b in digest: result.add(toHex(b, 2).toLowerAscii())

proc parseRoster(path: string): (Table[string, RosterEntry], string) =
  let content = readFile(path)
  var tbl = initTable[string, RosterEntry]()
  var idx = 0
  for raw in content.splitLines():
    let line = raw.strip()
    inc idx
    if line.len == 0 or idx == 1: continue
    let closeQ = if line.startsWith("\""): line.find('"', 1) else: line.find(',')
    let seats = if line.startsWith("\""): line[1 ..< closeQ] else: line[0 ..< closeQ]
    let rest = line[closeQ + 1 .. ^1].strip(leading = true, trailing = false, chars = {','})
    let fields = rest.split(',')
    doAssert fields.len == 2 and fields[0].strip() in ["train", "development", "heldout"]
    tbl[seats] = RosterEntry(split: fields[0].strip(), assignmentSha256: fields[1].strip())
  (tbl, sha256Hex(content))

proc appleSeatsKey(game: Sim): string =
  var seats: seq[int]
  for s in 0 ..< Seats:
    if game.cogs[s].farm == fApple: seats.add(s)
  seats.sort()
  seats.mapIt($it).join(",")

proc initVariantSim(variantConfig: JsonNode, seed: int): Sim =
  var cfg = defaultGameConfig()
  let rt = copy(variantConfig)
  rt["tokens"] = %((0 ..< Seats).toSeq().mapIt("t" & $it))
  rt["seed"] = %seed
  cfg.update($rt)
  result = initSim(cfg)
  result.recordFrames = false

proc focalOrder(view: Sim, slot: int, teacher: TeacherKind): (Order, int, bool, JsonNode) =
  let cog = view.cogs[slot]
  var order = homesteaderOrder(view, slot)
  order.say = ""
  order.notes = ""
  if teacher == tkOfferOff:
    return (order, 0, false, newJNull())
  let canon = canonicalOffer(cog.farm)
  var selected = canon
  var visQuotes = 0
  var changed = false
  var obsQuote = newJNull()
  if teacher in [tkMirror, tkValueAware]:
    let obs = view.observationJson(slot)
    let myFarm = obs["you"]["farmType"]
    for neighbor in obs["view"]["cogs"]:
      let quote = neighbor["offer"]
      if quote.kind == JNull or quote["want"]["fruit"] != myFarm: continue
      inc visQuotes
      let qGiveN = quote["give"]["n"].getInt()
      let qWantN = quote["want"]["n"].getInt()
      if teacher == tkValueAware and
          qGiveN * view.config.craveScore <= qWantN * view.config.ownScore:
        continue
      selected = Offer(active: true, giveFruit: cog.farm, giveN: qWantN,
        wantFruit: cog.craved(), wantN: qGiveN)
      obsQuote = quote
      changed = (selected != canon)
      break
  order.hasOfferKey = true
  order.withdraw = false
  order.offer = selected
  (order, visQuotes, changed, obsQuote)

proc partnerOrder(view: Sim, slot: int, partner: PartnerKind, willingSeat: int): Order =
  if slot != willingSeat or partner == pkIgnoring:
    return homesteaderOrder(view, slot)
  case partner
  of pkRareJoiner1v6: result = scriptedOrder(view, slot, skHauler)
  of pkProdCanonical1v6:
    result = homesteaderOrder(view, slot)
    result.hasOfferKey = true
    result.withdraw = false
    result.offer = canonicalOffer(view.cogs[slot].farm)
  of pkProd1For1_1v6:
    result = homesteaderOrder(view, slot)
    result.hasOfferKey = true
    result.withdraw = false
    result.offer = Offer(active: true, giveFruit: view.cogs[slot].farm, giveN: 1,
      wantFruit: view.cogs[slot].craved(), wantN: 1)
  of pkIgnoring: result = homesteaderOrder(view, slot)

proc parseAndVerify(order: Order, view: Sim, slot: int): (JsonNode, Order) =
  let wire = orderJson(order)
  var parsed = parseOrder(wire, view, slot)
  doAssert not parsed.clamped and orderJson(parsed) == wire
  parsed.source = osScripted
  (wire, parsed)

when isMainModule:
  var
    output, rosterPath, teacherName, seedsRaw = ""
    variant = "concentric-rivers"
    promptVariant = "mixed"
    promptSeed = 0
    partnersRaw = "ignoring,rare_joiner_1v6,productive_canonical_1v6,productive_1for1_1v6"
    heldoutPartnersRaw = "productive_1for3_1v6,productive_1for6_1v6,greedy_1for3,greedy_1for6,mirror"

  for a in commandLineParams():
    let eq = a.find('=')
    if not a.startsWith("--") or eq < 0: quit("expected --key=value, got: " & a, 1)
    let (k, v) = (a[2 ..< eq], a[eq + 1 .. ^1])
    case k
    of "output": output = v
    of "roster": rosterPath = v
    of "teacher": teacherName = v
    of "seeds": seedsRaw = v
    of "variant": variant = v
    of "prompt-variant": promptVariant = v
    of "prompt-seed": promptSeed = parseInt(v)
    of "partners": partnersRaw = v
    of "heldout-partners": heldoutPartnersRaw = v
    else: quit("unknown flag: " & k, 1)

  doAssert output.len > 0 and rosterPath.len > 0 and teacherName.len > 0 and seedsRaw.len > 0
  doAssert variant in Variants and not (dirExists(output) or fileExists(output))
  let teacher = parseEnum[TeacherKind](teacherName)
  let partners = partnersRaw.split(',').filterIt(it.strip().len > 0).mapIt(parseEnum[PartnerKind](it.strip()))
  let seeds = seedsRaw.split(',').filterIt(it.strip().len > 0).mapIt(parseInt(it.strip()))
  let configured = promptSelection(%*{"promptVariant": promptVariant, "promptSeed": promptSeed})
  doAssert configured.selectedVariant notin {pvHeldoutBriefing, pvHeldoutReference}

  let (roster, rosterSha) = parseRoster(rosterPath)
  createDir(output)
  let
    exporterRev = execProcess("git rev-parse HEAD").strip()
    baseRev = execProcess("git merge-base HEAD main").strip()
    dirty = execProcess("git status --porcelain").strip().len > 0
    exporterFileSha = sha256Hex(readFile("tools/export_coop_study.nim"))
    fundingMode = if teacher == tkOfferOff: "withdrawn" else: "always"
    armSlug = case teacher
      of tkOfferOff: "self_only"
      of tkOfferOn: "coop_canonical"
      of tkMirror: "coop_mirror"
      of tkValueAware: "coop_value_aware"
    teacherClass = case teacher
      of tkOfferOff: "self_only_withdrawn_control"
      of tkOfferOn: "fixed_price_passive_offer_mechanics_control"
      of tkMirror: "adaptive_mirror_visible_quote_teacher"
      of tkValueAware: "adaptive_gross_unit_value_selective_teacher"

  var variantConfig: JsonNode
  for entry in parseFile("coworld_manifest_template.json")["variants"]:
    if entry["id"].getStr() == variant: variantConfig = entry["game_config"]
  doAssert not variantConfig.isNil

  var
    splitRows = {"train": newSeq[string](), "development": newSeq[string]()}.toTable
    splitMeta = {"train": newSeq[string](), "development": newSeq[string]()}.toTable
    splitFams = {"train": initHashSet[string](), "development": initHashSet[string]()}.toTable
    splitAssigns = {"train": initHashSet[string](), "development": initHashSet[string]()}.toTable
    wordingCounts = {"train": 0, "development": 0}.toTable
    episodeFamilies = newJObject()
    runs = newJArray()

  for partner in partners:
    var splitIdx = {"train": 0, "development": 0}.toTable
    for seed in seeds:
      let probe = initVariantSim(variantConfig, seed)
      let famKey = appleSeatsKey(probe)
      let entry = roster[famKey]
      doAssert entry.split != "heldout", "heldout allocation refused: seed=" & $seed
      let perSplit = splitIdx[entry.split]
      inc splitIdx[entry.split]
      let focalRank = perSplit mod 4
      let partnerRank = ((perSplit div 4) + (perSplit mod 4)) mod 4
      var appleSeats, bananaSeats: seq[int]
      for s in 0 ..< Seats:
        if probe.cogs[s].farm == fApple: appleSeats.add(s) else: bananaSeats.add(s)

      for focalSeat in [appleSeats[focalRank], bananaSeats[focalRank]]:
        var game = initVariantSim(variantConfig, seed)
        splitFams[entry.split].incl(famKey)
        splitAssigns[entry.split].incl(entry.assignmentSha256)
        var selection = configured
        if selection.variant == pvMixed: selection.seed += wordingCounts[entry.split]
        inc wordingCounts[entry.split]

        var willingSeat = -1
        if partner != pkIgnoring:
          let opp = if game.cogs[focalSeat].farm == fApple: bananaSeats else: appleSeats
          willingSeat = opp[partnerRank]

        let epId = "fruit-market-coop-" & variant & "-s" & $seed & "-" & teacherName &
          "-" & fundingMode & "-vs-" & $partner & "-f" & $focalSeat & "-" &
          $selection.variant & "-" & $selection.selectedVariant & "-" & $selection.seed
        episodeFamilies[epId] = %entry.assignmentSha256

        var pending: seq[(JsonNode, JsonNode)]
        var postedTurns, fundedTurns, visQuoteRounds, noncanonTurns = 0
        while not game.done:
          let view = game
          var orders: array[Seats, Order]
          for s in 0 ..< Seats:
            let (rawOrd, visQ, chg, obsQ) =
              if s == focalSeat: focalOrder(view, s, teacher)
              else: (partnerOrder(view, s, partner, willingSeat), 0, false, newJNull())
            let (wire, parsed) = parseAndVerify(rawOrd, view, s)
            orders[s] = parsed
            if s == focalSeat:
              let cog = view.cogs[s]
              let posted = parsed.hasOfferKey and (not parsed.withdraw) and parsed.offer.active
              let funded = posted and (cog.invOf(cog.farm) >= parsed.offer.giveN)
              if posted: inc postedTurns
              if funded: inc fundedTurns
              if visQ > 0: inc visQuoteRounds
              if chg: inc noncanonTurns
              let sysP = systemPrompt(view, s, selection)
              let usrP = userPrompt(view, s, OperatorPrompt)
              let decId = view.round * Seats + s
              let ex = %*{
                "episode_id": epId, "seed": "fruit-market-" & $seed, "decision_id": decId,
                "prompt": [{"role": "system", "content": sysP}, {"role": "user", "content": usrP}],
                "completion": [{"role": "assistant", "content": $wire}],
                "game": "fruit-market", "action_schema_revision": "fruit-market-order-v1",
                "inference_mode": "bare-json",
              }
              let meta = %*{
                "episode_id": epId, "seed": "fruit-market-" & $seed, "decision_id": decId,
                "prompt_template": selection.promptMetadata(sysP, usrP),
                "split": entry.split, "seat": s, "farm": $cog.farm,
                "teacher_arm": teacherName, "teacher_class": teacherClass,
                "partner_policy": $partner, "willing_partner_seat": willingSeat,
                "focal_rank": focalRank, "partner_rank": (if willingSeat >= 0: partnerRank else: -1),
                "family": {"apple_seats_zero_indexed": famKey, "split": entry.split,
                  "assignment_sha256": entry.assignmentSha256, "roster_sha256": rosterSha},
                "turn_state": {"round": view.round, "own_inv": cog.invOf(cog.farm),
                  "offer_posted": posted, "offer_funded_at_post": funded,
                  "visible_partner_quotes": visQ, "offer_changed_from_canonical": chg,
                  "observed_quote": obsQ},
              }
              pending.add((ex, meta))
          game.setRoundOrders(orders)
          game.runRound()

        doAssert game.reason == "complete" and pending.len > 0
        var focalScore, partnerScore, focalPartnerTrades = 0
        for s in 0 ..< Seats:
          if s == focalSeat: focalScore += game.cogs[s].score
          else: partnerScore += game.cogs[s].score
        for ev in game.events:
          if ev.kind == evTrade and (ev.a == focalSeat or ev.b == focalSeat):
            inc focalPartnerTrades
        let outcome = game.resultsJson()
        let partnerMean = partnerScore.float / float(Seats - 1)
        let jointSum = focalScore + partnerScore
        for item in pending.mitems:
          item[1]["realized_outcome"] = %*{
            "reason": game.reason, "rounds": outcome["rounds"], "seat_score": focalScore,
            "partner_mean_score": partnerMean, "joint_score_sum": jointSum,
            "focal_partner_trades": focalPartnerTrades,
          }
          splitRows[entry.split].add($item[0])
          splitMeta[entry.split].add($item[1])
        runs.add(%*{
          "episode_id": epId, "seed": seed, "split": entry.split,
          "apple_seats_zero_indexed": famKey, "assignment_sha256": entry.assignmentSha256,
          "partner_policy": $partner, "focal_rank": focalRank,
          "partner_rank": (if willingSeat >= 0: partnerRank else: -1),
          "decisions": pending.len, "offer_posted_turns": postedTurns,
          "offer_funded_turns": fundedTurns, "visible_quote_rounds": visQuoteRounds,
          "noncanonical_offer_turns": noncanonTurns, "focal_partner_trades": focalPartnerTrades,
          "focal_mean_score": focalScore.float, "partner_mean_score": partnerMean,
          "joint_score_sum": jointSum,
        })

  doAssert (splitFams["train"] * splitFams["development"]).len == 0
  let
    trainBody = if splitRows["train"].len > 0: splitRows["train"].join("\n") & "\n" else: ""
    valBody = if splitRows["development"].len > 0: splitRows["development"].join("\n") & "\n" else: ""
    metaBody = (splitMeta["train"] & splitMeta["development"]).join("\n") & "\n"
    trainSha = sha256Hex(trainBody)
    valSha = sha256Hex(valBody)
    metaSha = sha256Hex(metaBody)
  writeFile(output / "train.jsonl", trainBody)
  writeFile(output / "validation.jsonl", valBody)
  writeFile(output / "metadata.jsonl", metaBody)

  let
    trainAssignList = splitAssigns["train"].toSeq().sorted()
    devAssignList = splitAssigns["development"].toSeq().sorted()
    wordings = if configured.variant == pvMixed:
      @["canonical", "plain", "numbered", "questions", "reordered"]
      else: @[$configured.selectedVariant]

  writeFile(output / "split_metadata.json", pretty(%*{
    "game": "fruit-market", "source_revision": exporterRev,
    "base_engine_revision": baseRev, "exporter_revision": exporterRev,
    "exporter_dirty": dirty, "exporter_file_sha256": exporterFileSha,
    "variant": variant, "arm": armSlug, "teacher_arm": teacherName,
    "teacher_class": teacherClass, "family_hash_scheme": "fruit-market-allocation-roster-v1",
    "roster_sha256": rosterSha, "train_families": trainAssignList,
    "validation_families": devAssignList, "train_assignments": trainAssignList,
    "development_assignments": devAssignList, "heldout_assignments": newJArray(),
    "train_partner_policies": partners.mapIt($it),
    "heldout_partner_policies": heldoutPartnersRaw.split(','),
    "prompt_wordings_train": wordings, "prompt_wordings_validation": wordings,
    "episode_families": episodeFamilies,
  }) & "\n")

  writeFile(output / "manifest.json", pretty(%*{
    "schema_version": 2, "mode": "coop_matched_arms", "game": "fruit-market",
    "variant": variant, "source_revision": exporterRev,
    "base_engine_revision": baseRev, "exporter_revision": exporterRev,
    "exporter_dirty": dirty, "exporter_file_sha256": exporterFileSha,
    "roster_sha256": rosterSha, "teacher_arm": teacherName,
    "teacher_class": teacherClass, "split_disjoint_verified": true,
    "files": {"train.jsonl": trainSha, "validation.jsonl": valSha, "metadata.jsonl": metaSha},
    "train_examples": splitRows["train"].len, "validation_examples": splitRows["development"].len,
    "heldout_examples": 0,
    "unique_families": {"train": splitFams["train"].len, "development": splitFams["development"].len, "heldout": 0},
    "runs": runs,
  }) & "\n")
  echo "train=", splitRows["train"].len, " validation=", splitRows["development"].len
