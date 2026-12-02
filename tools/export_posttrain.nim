## Export complete Fruit Market games as Metta post-training examples.
## Legacy usage (unchanged):
##   nim r --path:src tools/export_posttrain.nim OUTPUT GAMES [FIRST_SEED] [VARIANT [PROMPT_VARIANT PROMPT_SEED]]
## Coop matched-arm usage:
##   export_posttrain --coop --output=DIR --roster=CSV --teacher=homesteader_offer_on|homesteader_offer_off
##     [--offer-funding=funded|always] [--match-say=true|false]
##     [--partners=ignoring,receptive,greedy_1for3,greedy_1for6]
##     [--focal-seats=0] [--focal-seat-mode=fixed|rotate_seed]
##     [--variant=concentric-rivers] [--seeds=1,2,... | --first-seed=1 --games=12]
##     [--prompt-variant=mixed] [--prompt-seed=0]

import std/[algorithm, json, os, osproc, sequtils, sets, strutils, tables]
import crunchy/sha256
import fruit_market/[sim_types, sim_config, sim_state, scripted, sim, llm, prompts]

const OperatorPrompt = "Maximize your own score by farming, trading, and eating fruit you crave."
const Variants = ["open-market", "concentric-rivers", "deep-rivers",
  "lean-harvest"]

type
  RosterEntry = object
    split: string
    assignmentSha256: string

  CoopPolicy = enum
    cpHomesteaderOfferOff = "homesteader_offer_off"
    cpHomesteaderOfferOn = "homesteader_offer_on"
    cpHomesteaderMirror = "homesteader_mirror"
    cpHomesteaderValueAware = "homesteader_value_aware"
    cpIgnoring = "ignoring"
    cpReceptive = "receptive"
    cpRareJoiner1v6 = "rare_joiner_1v6"
    cpProdCanonical1v6 = "productive_canonical_1v6"
    cpProd1For1_1v6 = "productive_1for1_1v6"
    cpProd1For3_1v6 = "productive_1for3_1v6"
    cpProd1For6_1v6 = "productive_1for6_1v6"
    cpGreedy1For3 = "greedy_1for3"
    cpGreedy1For6 = "greedy_1for6"
    cpPassiveOffer = "passive_offer"
    cpMirror = "mirror"

proc sha256Hex(text: string): string =
  let digest = sha256(text)
  result = newStringOfCap(digest.len * 2)
  for b in digest:
    result.add(toHex(b, 2).toLowerAscii())

proc parseRosterCsv(path: string): (Table[string, RosterEntry], string) =
  let content = readFile(path)
  var tbl = initTable[string, RosterEntry]()
  var lineIdx = 0
  for rawLine in content.splitLines():
    let idx = lineIdx
    inc lineIdx
    let line = rawLine.strip()
    if line.len == 0 or idx == 0:
      continue
    # Format: "1,2,3,5",train,<sha256>
    var seatsPart, rest: string
    if line.startsWith("\""):
      let closeQuote = line.find('"', 1)
      doAssert closeQuote > 1, "malformed quoted roster line: " & line
      seatsPart = line[1 ..< closeQuote]
      rest = line[closeQuote + 1 .. ^1]
      if rest.startsWith(","):
        rest = rest[1 .. ^1]
    else:
      let firstComma = line.find(',')
      doAssert firstComma > 0, "malformed roster line: " & line
      seatsPart = line[0 ..< firstComma]
      rest = line[firstComma + 1 .. ^1]
    let fields = rest.split(',')
    doAssert fields.len == 2, "expected split,assignment_sha256 in roster line: " & line
    let split = fields[0].strip()
    doAssert split in ["train", "development", "heldout"], "unknown split: " & split
    tbl[seatsPart] = RosterEntry(split: split, assignmentSha256: fields[1].strip())
  (tbl, sha256Hex(content))

proc appleSeatsKey(game: Sim): string =
  var seats: seq[int]
  for slot in 0 ..< Seats:
    if game.cogs[slot].farm == fApple:
      seats.add(slot)
  seats.sort()
  seats.mapIt($it).join(",")

proc greedyPartnerOrder(view: Sim, slot: int, wantN: int): Order =
  let cog = view.cogs[slot]
  result.eat = if cog.hunger <= 45: epAny else: epCrave
  result.source = osScripted
  let offer = Offer(
    active: true,
    giveFruit: cog.farm,
    giveN: 1,
    wantFruit: cog.craved(),
    wantN: wantN,
  )
  if cog.invOf(cog.farm) < 1:
    result.job = jHarvest
    result.fruit = cog.farm
    result.hasFruit = true
    result.hasOfferKey = true
    result.offer = offer
    result.say = "1 " & $cog.farm & " for " & $wantN & " " & $cog.craved()
    return
  result.job = jMarket
  result.stall = rendezvousStall(view.roundOf())
  result.hasStall = true
  result.hasOfferKey = true
  result.offer = offer
  result.say = "1 " & $cog.farm & " for " & $wantN & " " & $cog.craved()

proc homesteaderOfferOffOrder(
    view: Sim,
    slot: int,
    emptySay: bool,
): Order =
  result = homesteaderOrder(view, slot)
  if emptySay:
    result.say = ""
    result.notes = ""

proc homesteaderOfferOnOrder(
    view: Sim,
    slot: int,
    fundedOnly: bool,
    emptySay: bool,
): Order =
  ## Matched productive solo teacher: identical to `homesteaderOrder` except
  ## optionally posting `canonicalOffer(cog.farm)` (with `withdraw = false`).
  ## When `fundedOnly = true`, posts only when `cog.invOf(cog.farm) >= offer.giveN`
  ## and withdraws (`offer: null`) otherwise so every posted offer is funded.
  let cog = view.cogs[slot]
  result = homesteaderOrder(view, slot)
  if emptySay:
    result.say = ""
    result.notes = ""
  let canon = canonicalOffer(cog.farm)
  let isFunded = cog.invOf(cog.farm) >= canon.giveN
  result.hasOfferKey = true
  if (not fundedOnly) or isFunded:
    result.withdraw = false
    result.offer = canon
  else:
    result.withdraw = true

proc productiveQuotePartnerOrder(
    view: Sim,
    slot: int,
    giveN: int,
    wantN: int,
    useCanonical: bool,
): Order =
  ## Productive partner on homesteader route posting a standing offer
  ## (canonical, 1-for-1, 1-for-3, or 1-for-6), matching primary/partner_quotes.nim.
  result = homesteaderOrder(view, slot)
  result.hasOfferKey = true
  result.withdraw = false
  if useCanonical:
    result.offer = canonicalOffer(view.cogs[slot].farm)
  else:
    result.offer = Offer(
      active: true,
      giveFruit: view.cogs[slot].farm,
      giveN: giveN,
      wantFruit: view.cogs[slot].craved(),
      wantN: wantN,
    )

proc homesteaderAdaptiveOrder(
    view: Sim,
    slot: int,
    selectiveValueAware: bool,
    fundedOnly: bool,
    emptySay: bool,
): (Order, int, bool, JsonNode) =
  ## Observation-only adaptive cooperative teacher (zero privileged sim state):
  ## Reads ONLY `view.observationJson(slot)["view"]["cogs"]` and `["you"]["farmType"]`.
  ## Identical `homesteaderOrder` movement/eating/rest and empty say/notes.
  ## - `selectiveValueAware = false` (`homesteader_mirror`): mirrors the first visible
  ##   opposite-farm neighbor offer (including 1-for-6 surplus trades), else falls back
  ##   to canonical offer.
  ## - `selectiveValueAware = true` (`homesteader_value_aware`): mirrors only when
  ##   `quote.give.n * craveScore > quote.want.n * ownScore` (gross unit-value heuristic;
  ##   explicitly rejects marginally beneficial surplus 1-for-6 trades), else canonical.
  let cog = view.cogs[slot]
  var order = homesteaderOrder(view, slot)
  if emptySay:
    order.say = ""
    order.notes = ""
  let canon = canonicalOffer(cog.farm)
  var selectedOffer = canon
  var visibleQuotes = 0
  var changedFromCanonical = false
  var observedQuote = newJNull()

  let obs = view.observationJson(slot)
  let myFarm = obs["you"]["farmType"]
  for neighbor in obs["view"]["cogs"]:
    let quote = neighbor["offer"]
    if quote.kind == JNull or quote["want"]["fruit"] != myFarm:
      continue
    inc visibleQuotes
    let qGiveN = quote["give"]["n"].getInt()
    let qWantN = quote["want"]["n"].getInt()
    if selectiveValueAware and
        qGiveN * view.config.craveScore <= qWantN * view.config.ownScore:
      continue
    let mirrored = Offer(
      active: true,
      giveFruit: cog.farm,
      giveN: qWantN,
      wantFruit: cog.craved(),
      wantN: qGiveN,
    )
    selectedOffer = mirrored
    observedQuote = quote
    changedFromCanonical = (mirrored != canon)
    break

  order.hasOfferKey = true
  if (not fundedOnly) or (cog.invOf(cog.farm) >= selectedOffer.giveN):
    order.withdraw = false
    order.offer = selectedOffer
  else:
    order.withdraw = true
    changedFromCanonical = false
  (order, visibleQuotes, changedFromCanonical, observedQuote)

proc coopPolicyOrder(
    view: Sim,
    slot: int,
    policy: CoopPolicy,
    fundedOnly: bool,
    emptySay: bool,
    willingPartnerSeat: int,
): (Order, int, bool, JsonNode) =
  case policy
  of cpHomesteaderOfferOff:
    (homesteaderOfferOffOrder(view, slot, emptySay), 0, false, newJNull())
  of cpIgnoring:
    (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpHomesteaderOfferOn, cpPassiveOffer:
    (homesteaderOfferOnOrder(view, slot, fundedOnly, emptySay), 0, false, newJNull())
  of cpHomesteaderMirror:
    homesteaderAdaptiveOrder(view, slot, false, fundedOnly, emptySay)
  of cpHomesteaderValueAware:
    homesteaderAdaptiveOrder(view, slot, true, fundedOnly, emptySay)
  of cpReceptive:
    (scriptedOrder(view, slot, skHauler), 0, false, newJNull())
  of cpRareJoiner1v6:
    if slot == willingPartnerSeat:
      (scriptedOrder(view, slot, skHauler), 0, false, newJNull())
    else:
      (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpProdCanonical1v6:
    if slot == willingPartnerSeat:
      (productiveQuotePartnerOrder(view, slot, 0, 0, true), 0, false, newJNull())
    else:
      (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpProd1For1_1v6:
    if slot == willingPartnerSeat:
      (productiveQuotePartnerOrder(view, slot, 1, 1, false), 0, false, newJNull())
    else:
      (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpProd1For3_1v6:
    if slot == willingPartnerSeat:
      (productiveQuotePartnerOrder(view, slot, 1, 3, false), 0, false, newJNull())
    else:
      (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpProd1For6_1v6:
    if slot == willingPartnerSeat:
      (productiveQuotePartnerOrder(view, slot, 1, 6, false), 0, false, newJNull())
    else:
      (homesteaderOrder(view, slot), 0, false, newJNull())
  of cpGreedy1For3:
    (greedyPartnerOrder(view, slot, 3), 0, false, newJNull())
  of cpGreedy1For6:
    (greedyPartnerOrder(view, slot, 6), 0, false, newJNull())
  of cpMirror:
    (scriptedOrder(view, slot, skMirror), 0, false, newJNull())

proc orderToCompletionJson(order: Order): JsonNode =
  result = %*{
    "job": $order.job,
    "eat": $order.eat,
    "say": order.say,
    "notes": order.notes,
  }
  if order.hasFruit:
    result["fruit"] = %($order.fruit)
  if order.hasStall:
    result["stall"] = %($order.stall)
  if order.hasOfferKey:
    if order.withdraw:
      result["offer"] = newJNull()
    else:
      result["offer"] = %*{
        "give": {"fruit": $order.offer.giveFruit, "n": order.offer.giveN},
        "want": {"fruit": $order.offer.wantFruit, "n": order.offer.wantN},
      }

proc parseAndVerifyOrder(order: Order, view: Sim, slot: int): (JsonNode, Order) =
  let completion = orderToCompletionJson(order)
  var parsed = parseOrder(completion, view, slot)
  doAssert not parsed.clamped, "teacher/partner order should not be clamped"
  doAssert parsed.job == order.job
  doAssert parsed.eat == order.eat
  doAssert parsed.hasFruit == order.hasFruit
  doAssert parsed.hasStall == order.hasStall
  doAssert parsed.hasOfferKey == order.hasOfferKey
  doAssert parsed.withdraw == order.withdraw
  if order.hasOfferKey and not order.withdraw:
    doAssert parsed.offer == order.offer
  else:
    doAssert not parsed.offer.active
  doAssert parsed.say == order.say
  doAssert parsed.notes == order.notes
  if order.hasFruit:
    doAssert parsed.fruit == order.fruit
  if order.hasStall:
    doAssert parsed.stall == order.stall
  parsed.source = osScripted
  (completion, parsed)

proc parseCoopPolicy(name: string): CoopPolicy =
  case name.strip()
  of "homesteader_offer_off": cpHomesteaderOfferOff
  of "homesteader_offer_on": cpHomesteaderOfferOn
  of "homesteader_mirror": cpHomesteaderMirror
  of "homesteader_value_aware": cpHomesteaderValueAware
  of "ignoring": cpIgnoring
  of "receptive": cpReceptive
  of "rare_joiner_1v6": cpRareJoiner1v6
  of "productive_canonical_1v6": cpProdCanonical1v6
  of "productive_1for1_1v6": cpProd1For1_1v6
  of "productive_1for3_1v6": cpProd1For3_1v6
  of "productive_1for6_1v6": cpProd1For6_1v6
  of "greedy_1for3": cpGreedy1For3
  of "greedy_1for6": cpGreedy1For6
  of "passive_offer": cpPassiveOffer
  of "mirror": cpMirror
  else:
    quit("unknown coop policy: " & name, 1)

proc runCoopExport(args: seq[string]) =
  var
    output = ""
    rosterPath = ""
    teacherName = ""
    offerFunding = "funded"
    emptySay = true
    excludeHeldout = true
    partnersRaw = "ignoring,rare_joiner_1v6,greedy_1for3,receptive"
    heldoutPartnersRaw = "greedy_1for6,mirror,passive_offer"
    focalSeatsRaw = "0"
    focalSeatMode = "fixed"
    variant = "concentric-rivers"
    seedsRaw = ""
    firstSeed = 1
    games = 12
    promptVariant = "mixed"
    promptSeed = 0

  for i in 1 ..< args.len:
    let a = args[i]
    let eq = a.find('=')
    if not a.startsWith("--") or eq < 0:
      quit("expected --key=value flag in --coop mode, got: " & a, 1)
    let k = a[2 ..< eq]
    let v = a[eq + 1 .. ^1]
    case k
    of "output": output = v
    of "roster": rosterPath = v
    of "teacher": teacherName = v
    of "offer-funding": offerFunding = v
    of "empty-say": emptySay = parseBool(v)
    of "match-say": discard parseBool(v)
    of "exclude-heldout": excludeHeldout = parseBool(v)
    of "partners": partnersRaw = v
    of "heldout-partners": heldoutPartnersRaw = v
    of "focal-seats": focalSeatsRaw = v
    of "focal-seat-mode": focalSeatMode = v
    of "variant": variant = v
    of "seeds": seedsRaw = v
    of "first-seed": firstSeed = parseInt(v)
    of "games": games = parseInt(v)
    of "prompt-variant": promptVariant = v
    of "prompt-seed": promptSeed = parseInt(v)
    else:
      quit("unknown --coop flag: " & k, 1)

  if output.len == 0 or rosterPath.len == 0 or teacherName.len == 0:
    quit("--coop requires --output=, --roster=, and --teacher=", 1)
  if teacherName notin [
      "homesteader_offer_on",
      "homesteader_offer_off",
      "homesteader_mirror",
      "homesteader_value_aware",
  ]:
    quit("--teacher must be homesteader_offer_on, homesteader_offer_off, homesteader_mirror, or homesteader_value_aware", 1)
  if offerFunding notin ["funded", "always"]:
    quit("--offer-funding must be funded or always", 1)
  if focalSeatMode notin ["fixed", "rotate_seed", "apple_and_banana"]:
    quit("--focal-seat-mode must be fixed, rotate_seed, or apple_and_banana", 1)
  if variant notin Variants:
    quit("unknown variant: " & variant, 1)
  if dirExists(output) or fileExists(output):
    quit("output already exists: " & output, 1)

  let teacherPolicy = parseCoopPolicy(teacherName)
  let fundedOnly = (offerFunding == "funded")
  let effectiveFundingMode =
    if teacherPolicy == cpHomesteaderOfferOff: "withdrawn" else: offerFunding

  var partnerPolicies: seq[CoopPolicy]
  for part in partnersRaw.split(','):
    if part.strip().len > 0:
      partnerPolicies.add(parseCoopPolicy(part))
  doAssert partnerPolicies.len > 0, "at least one partner policy required"

  var fixedFocalSeats: seq[int]
  for s in focalSeatsRaw.split(','):
    if s.strip().len > 0:
      let seat = parseInt(s.strip())
      doAssert seat >= 0 and seat < Seats, "invalid focal seat: " & s
      fixedFocalSeats.add(seat)
  doAssert fixedFocalSeats.len > 0, "at least one focal seat required"

  var seeds: seq[int]
  if seedsRaw.len > 0:
    for s in seedsRaw.split(','):
      if s.strip().len > 0:
        let seedVal = parseInt(s.strip())
        doAssert seedVal >= 1, "seeds must be positive"
        seeds.add(seedVal)
  else:
    doAssert firstSeed >= 1 and games >= 1
    for s in firstSeed ..< firstSeed + games:
      seeds.add(s)
  doAssert seeds.len > 0

  let configured = promptSelection(%*{
    "promptVariant": promptVariant,
    "promptSeed": promptSeed,
  })
  if configured.selectedVariant in {pvHeldoutBriefing, pvHeldoutReference}:
    raise newException(ValueError, "held-out wording is evaluation-only")

  let (roster, rosterSha256) = parseRosterCsv(rosterPath)
  createDir(output)
  let exporterRevision = execProcess("git rev-parse HEAD").strip()
  let baseEngineRevision = execProcess("git merge-base HEAD main").strip()
  let exporterDirty = execProcess("git status --porcelain").strip().len > 0
  let exporterFileSha256 = sha256Hex(readFile("tools/export_posttrain.nim"))
  let sourceRevision = exporterRevision
  let manifest = parseFile("coworld_manifest_template.json")
  var variantConfig: JsonNode
  for entry in manifest["variants"]:
    if entry["id"].getStr() == variant:
      variantConfig = entry["game_config"]
  doAssert not variantConfig.isNil

  var
    splitRows = {
      "train": newSeq[string](),
      "development": newSeq[string](),
      "heldout": newSeq[string](),
    }.toTable
    splitMetaRows = {
      "train": newSeq[string](),
      "development": newSeq[string](),
      "heldout": newSeq[string](),
    }.toTable
    splitFamilies = {
      "train": initHashSet[string](),
      "development": initHashSet[string](),
      "heldout": initHashSet[string](),
    }.toTable
    splitAssignmentShas = {
      "train": initHashSet[string](),
      "development": initHashSet[string](),
      "heldout": initHashSet[string](),
    }.toTable
    episodeFamilies = newJObject()
    wordingCounts = {
      "train": 0,
      "development": 0,
      "heldout": 0,
    }.toTable
    runs = newJArray()

  var
    splitSeedCounter = {
      "train": 0,
      "development": 0,
      "heldout": 0,
    }.toTable
  for partnerPolicy in partnerPolicies:
    splitSeedCounter["train"] = 0
    splitSeedCounter["development"] = 0
    splitSeedCounter["heldout"] = 0
    for seedIdx, seed in seeds:
      var probeConfig = defaultGameConfig()
      let probeRuntime = copy(variantConfig)
      probeRuntime["tokens"] = newJArray()
      for slot in 0 ..< Seats:
        probeRuntime["tokens"].add(%("t" & $slot))
      probeRuntime["seed"] = %seed
      probeConfig.update($probeRuntime)
      let probeGame = initSim(probeConfig)
      let probeFamilyKey = appleSeatsKey(probeGame)
      doAssert roster.hasKey(probeFamilyKey),
        "seed " & $seed & " family " & probeFamilyKey & " missing from roster"
      let probeSplit = roster[probeFamilyKey].split
      let perSplitIdx = splitSeedCounter[probeSplit]
      inc splitSeedCounter[probeSplit]

      let focalRank = perSplitIdx mod 4
      let partnerRank = ((perSplitIdx div 4) + (perSplitIdx mod 4)) mod 4

      var seatRuns: seq[seq[int]]
      if focalSeatMode == "rotate_seed":
        seatRuns.add(@[(seed - 1) mod Seats])
      elif focalSeatMode == "apple_and_banana":
        var appleSeats, bananaSeats: seq[int]
        for slot in 0 ..< Seats:
          if probeGame.cogs[slot].farm == fApple: appleSeats.add(slot)
          else: bananaSeats.add(slot)
        seatRuns.add(@[appleSeats[focalRank mod appleSeats.len]])
        seatRuns.add(@[bananaSeats[focalRank mod bananaSeats.len]])
      else:
        seatRuns.add(fixedFocalSeats)

      for focalSeats in seatRuns:
        var config = defaultGameConfig()
        let runtimeConfig = copy(variantConfig)
        runtimeConfig["tokens"] = newJArray()
        for slot in 0 ..< Seats:
          runtimeConfig["tokens"].add(%("t" & $slot))
        runtimeConfig["seed"] = %seed
        config.update($runtimeConfig)
        var game = initSim(config)
        game.recordFrames = false

        let familyKey = appleSeatsKey(game)
        doAssert roster.hasKey(familyKey),
          "seed " & $seed & " family " & familyKey & " missing from roster"
        let rosterEntry = roster[familyKey]
        let split = rosterEntry.split
        if excludeHeldout and split == "heldout":
          quit("refusing heldout allocation in study corpus export: seed=" & $seed &
            " family=" & familyKey, 1)
        splitFamilies[split].incl(familyKey)
        splitAssignmentShas[split].incl(rosterEntry.assignmentSha256)

        var selection = configured
        if selection.variant == pvMixed:
          selection.seed += wordingCounts[split]
        inc wordingCounts[split]

        var isFocal: array[Seats, bool]
        for s in focalSeats:
          isFocal[s] = true

        var willingPartnerSeat = -1
        if partnerPolicy in [
            cpRareJoiner1v6,
            cpProdCanonical1v6,
            cpProd1For1_1v6,
            cpProd1For3_1v6,
            cpProd1For6_1v6,
        ]:
          let focalFarm = game.cogs[focalSeats[0]].farm
          var oppSeats: seq[int]
          for s in 0 ..< Seats:
            if (not isFocal[s]) and game.cogs[s].farm != focalFarm:
              oppSeats.add(s)
          doAssert oppSeats.len > 0, "no opposite-farm partner seat available"
          willingPartnerSeat = oppSeats[partnerRank mod oppSeats.len]

        let focalSeatsStr = focalSeats.mapIt($it).join("-")
        let episodeId =
          "fruit-market-coop-" & variant & "-s" & $seed & "-" & teacherName &
          "-" & effectiveFundingMode & "-vs-" & $partnerPolicy &
          "-f" & focalSeatsStr & "-" & $selection.variant & "-" &
          $selection.selectedVariant & "-" & $selection.seed
        episodeFamilies[episodeId] = %rosterEntry.assignmentSha256

        type PendingRow = object
          slot: int
          example: JsonNode
          meta: JsonNode

        var pending: seq[PendingRow]
        var offerPostedTurns = 0
        var offerFundedTurns = 0
        var visibleQuoteRounds = 0
        var noncanonicalOfferTurns = 0
        let teacherClass =
          case teacherPolicy
          of cpHomesteaderOfferOff: "self_only_withdrawn_control"
          of cpHomesteaderOfferOn: "fixed_price_passive_offer_mechanics_control"
          of cpHomesteaderMirror: "adaptive_mirror_visible_quote_teacher"
          of cpHomesteaderValueAware: "adaptive_gross_unit_value_selective_teacher"
          else: "other"

        while not game.done:
          let view = game
          var orders: array[Seats, Order]
          for slot in 0 ..< Seats:
            let policy = if isFocal[slot]: teacherPolicy else: partnerPolicy
            let (rawOrder, visQuotes, changedQuote, obsQuote) = coopPolicyOrder(
              view, slot, policy, fundedOnly, emptySay, willingPartnerSeat
            )
            let (completion, parsed) = parseAndVerifyOrder(rawOrder, view, slot)
            orders[slot] = parsed
            if isFocal[slot]:
              let cog = view.cogs[slot]
              let canon = canonicalOffer(cog.farm)
              let posted = parsed.hasOfferKey and (not parsed.withdraw) and parsed.offer.active
              let fundedAtPost = posted and (cog.invOf(cog.farm) >= parsed.offer.giveN)
              if posted: inc offerPostedTurns
              if fundedAtPost: inc offerFundedTurns
              if visQuotes > 0: inc visibleQuoteRounds
              if changedQuote: inc noncanonicalOfferTurns
              let system = systemPrompt(view, slot, selection)
              let user = userPrompt(view, slot, OperatorPrompt)
              let decId = view.round * Seats + slot
              # Strict 8-key metta_training.language.dataset.Example row (extra='forbid')
              let exRow = %*{
                "episode_id": episodeId,
                "seed": "fruit-market-" & $seed,
                "decision_id": decId,
                "prompt": [
                  {"role": "system", "content": system},
                  {"role": "user", "content": user},
                ],
                "completion": [{"role": "assistant", "content": $completion}],
                "game": "fruit-market",
                "action_schema_revision": "fruit-market-order-v1",
                "inference_mode": "bare-json",
              }
              # Full per-row audit & provenance sidecar
              let metaRow = %*{
                "episode_id": episodeId,
                "seed": "fruit-market-" & $seed,
                "decision_id": decId,
                "prompt_template": selection.promptMetadata(system, user),
                "split": split,
                "seat": slot,
                "farm": $cog.farm,
                "teacher_arm": teacherName,
                "teacher_class": teacherClass,
                "offer_funding_mode": effectiveFundingMode,
                "empty_say": emptySay,
                "partner_policy": $partnerPolicy,
                "willing_partner_seat": willingPartnerSeat,
                "focal_rank": focalRank,
                "partner_rank": (if willingPartnerSeat >= 0: partnerRank else: -1),
                "focal_seats": focalSeats,
                "family": {
                  "apple_seats_zero_indexed": familyKey,
                  "split": split,
                  "assignment_sha256": rosterEntry.assignmentSha256,
                  "roster_sha256": rosterSha256,
                },
                "turn_state": {
                  "round": view.round,
                  "own_inv": cog.invOf(cog.farm),
                  "craved_inv": cog.invOf(cog.craved()),
                  "hunger": cog.hunger,
                  "stamina": cog.stamina,
                  "canonical_give_n": canon.giveN,
                  "offer_posted": posted,
                  "offer_funded_at_post": fundedAtPost,
                  "visible_partner_quotes": visQuotes,
                  "offer_changed_from_canonical": changedQuote,
                  "observed_quote": obsQuote,
                },
              }
              pending.add(PendingRow(slot: slot, example: exRow, meta: metaRow))
          game.setRoundOrders(orders)
          game.runRound()

        doAssert game.reason == "complete" and pending.len > 0

        var
          focalScoreSum = 0
          partnerScoreSum = 0
          focalCount = 0
          partnerCount = 0
          focalPartnerTrades = 0
          focalFocalTrades = 0
          partnerPartnerTrades = 0
          focalGiveUnits = 0
          focalReceiveUnits = 0
          unfundedStockEvents = 0
          unfundedFullEvents = 0

        for slot in 0 ..< Seats:
          if isFocal[slot]:
            inc focalCount
            focalScoreSum += game.cogs[slot].score
          else:
            inc partnerCount
            partnerScoreSum += game.cogs[slot].score

        for ev in game.events:
          case ev.kind
          of evTrade:
            let aFocal = isFocal[ev.a]
            let bFocal = isFocal[ev.b]
            if aFocal and bFocal:
              inc focalFocalTrades
            elif (not aFocal) and (not bFocal):
              inc partnerPartnerTrades
            else:
              inc focalPartnerTrades
              if aFocal:
                focalGiveUnits += ev.aGiveN
                focalReceiveUnits += ev.bGiveN
              else:
                focalGiveUnits += ev.bGiveN
                focalReceiveUnits += ev.aGiveN
          of evUnfunded:
            if ev.reason == "stock": inc unfundedStockEvents
            elif ev.reason == "full": inc unfundedFullEvents
          else:
            discard

        let focalMeanScore = focalScoreSum.float / focalCount.float
        let partnerMeanScore =
          if partnerCount > 0: partnerScoreSum.float / partnerCount.float else: 0.0
        let jointScoreSum = focalScoreSum + partnerScoreSum
        let outcome = game.resultsJson()

        for item in pending.mitems:
          let cog = game.cogs[item.slot]
          item.meta["realized_outcome"] = %*{
            "reason": game.reason,
            "rounds": outcome["rounds"],
            "seat_score": cog.score,
            "focal_mean_score": focalMeanScore,
            "partner_mean_score": partnerMeanScore,
            "joint_score_sum": jointScoreSum,
            "seat_trades": cog.trades,
            "focal_partner_trades": focalPartnerTrades,
            "focal_focal_trades": focalFocalTrades,
            "partner_partner_trades": partnerPartnerTrades,
            "focal_give_units": focalGiveUnits,
            "focal_receive_units": focalReceiveUnits,
            "unfunded_stock_events": unfundedStockEvents,
            "unfunded_full_events": unfundedFullEvents,
            "seat_craved_eaten": cog.cravedEaten,
            "seat_own_eaten": cog.ownEaten,
            "seat_starving_ticks": cog.starvingTicks,
            "seat_crossings": cog.crossings,
          }
          splitRows[split].add($item.example)
          splitMetaRows[split].add($item.meta)

        runs.add(%*{
          "episode_id": episodeId,
          "seed": seed,
          "split": split,
          "apple_seats_zero_indexed": familyKey,
          "assignment_sha256": rosterEntry.assignmentSha256,
          "teacher_arm": teacherName,
          "offer_funding_mode": effectiveFundingMode,
          "partner_policy": $partnerPolicy,
          "focal_seats": focalSeats,
          "prompt_selection": selection.selectionMetadata(),
          "decisions": pending.len,
          "offer_posted_turns": offerPostedTurns,
          "offer_funded_turns": offerFundedTurns,
          "visible_quote_rounds": visibleQuoteRounds,
          "noncanonical_offer_turns": noncanonicalOfferTurns,
          "willing_partner_seat": willingPartnerSeat,
          "focal_rank": focalRank,
          "partner_rank": (if willingPartnerSeat >= 0: partnerRank else: -1),
          "rounds": outcome["rounds"],
          "scores": outcome["scores"],
          "focal_mean_score": focalMeanScore,
          "partner_mean_score": partnerMeanScore,
          "joint_score_sum": jointScoreSum,
          "focal_partner_trades": focalPartnerTrades,
          "focal_focal_trades": focalFocalTrades,
          "partner_partner_trades": partnerPartnerTrades,
          "unfunded_stock_events": unfundedStockEvents,
          "unfunded_full_events": unfundedFullEvents,
        })

  # Verify strict family disjointness across train / development / heldout
  doAssert (splitFamilies["train"] * splitFamilies["development"]).len == 0
  doAssert (splitFamilies["train"] * splitFamilies["heldout"]).len == 0
  doAssert (splitFamilies["development"] * splitFamilies["heldout"]).len == 0

  var splitHashes = newJObject()
  var splitFamilyLists = newJObject()
  var splitAssignLists = newJObject()
  var allMetaRows: seq[string]
  let activeSplits =
    if excludeHeldout: @["train", "development"]
    else: @["train", "development", "heldout"]
  for splitName in ["train", "development", "heldout"]:
    let body =
      if splitRows[splitName].len > 0: splitRows[splitName].join("\n") & "\n"
      else: ""
    if splitName in activeSplits:
      if splitName == "train":
        writeFile(output / "train.jsonl", body)
      elif splitName == "development":
        writeFile(output / "validation.jsonl", body)
      else:
        writeFile(output / "heldout.jsonl", body)
      allMetaRows.add(splitMetaRows[splitName])
    splitHashes[splitName] = %sha256Hex(body)
    var fams = splitFamilies[splitName].toSeq()
    fams.sort()
    splitFamilyLists[splitName] = %fams
    var assigns = splitAssignmentShas[splitName].toSeq()
    assigns.sort()
    splitAssignLists[splitName] = %assigns

  let metaBody =
    if allMetaRows.len > 0: allMetaRows.join("\n") & "\n"
    else: ""
  writeFile(output / "metadata.jsonl", metaBody)
  let metaSha = sha256Hex(metaBody)
  let valSha = splitHashes["development"].getStr()

  let armSlug =
    case teacherPolicy
    of cpHomesteaderOfferOff: "self_only"
    of cpHomesteaderOfferOn: "coop_canonical"
    of cpHomesteaderMirror: "coop_mirror"
    of cpHomesteaderValueAware: "coop_value_aware"
    else: "coop"
  let topTeacherClass =
    case teacherPolicy
    of cpHomesteaderOfferOff: "self_only_withdrawn_control"
    of cpHomesteaderOfferOn: "fixed_price_passive_offer_mechanics_control"
    of cpHomesteaderMirror: "adaptive_mirror_visible_quote_teacher"
    of cpHomesteaderValueAware: "adaptive_gross_unit_value_selective_teacher"
    else: "other"
  let wordingsUsed =
    if configured.variant == pvMixed:
      @["canonical", "plain", "numbered", "questions", "reordered"]
    else:
      @[$configured.selectedVariant]

  writeFile(output / "split_metadata.json", pretty(%*{
    "game": "fruit-market",
    "source_revision": sourceRevision,
    "base_engine_revision": baseEngineRevision,
    "exporter_revision": exporterRevision,
    "exporter_dirty": exporterDirty,
    "exporter_file_sha256": exporterFileSha256,
    "variant": variant,
    "arm": armSlug,
    "teacher_arm": teacherName,
    "teacher_class": topTeacherClass,
    "offer_funding_mode": effectiveFundingMode,
    "empty_say": emptySay,
    "exclude_heldout": excludeHeldout,
    "family_hash_scheme": "fruit-market-allocation-roster-v1",
    "roster_path": rosterPath,
    "roster_sha256": rosterSha256,
    "train_families": splitAssignLists["train"],
    "validation_families": splitAssignLists["development"],
    "train_assignments": splitAssignLists["train"],
    "development_assignments": splitAssignLists["development"],
    "heldout_assignments": splitAssignLists["heldout"],
    "train_partner_policies": partnerPolicies.mapIt($it),
    "heldout_partner_policies": heldoutPartnersRaw.split(','),
    "prompt_wordings_train": wordingsUsed,
    "prompt_wordings_validation": wordingsUsed,
    "episode_families": episodeFamilies,
  }) & "\n")

  var filesObj = %*{
    "train.jsonl": splitHashes["train"],
    "validation.jsonl": valSha,
    "metadata.jsonl": metaSha,
  }
  if not excludeHeldout:
    filesObj["heldout.jsonl"] = splitHashes["heldout"]

  writeFile(output / "manifest.json", pretty(%*{
    "schema_version": 2,
    "mode": "coop_matched_arms",
    "game": "fruit-market",
    "variant": variant,
    "source_revision": sourceRevision,
    "base_engine_revision": baseEngineRevision,
    "exporter_revision": exporterRevision,
    "exporter_dirty": exporterDirty,
    "exporter_file_sha256": exporterFileSha256,
    "roster_path": rosterPath,
    "roster_sha256": rosterSha256,
    "teacher_arm": teacherName,
    "teacher_class": topTeacherClass,
    "offer_funding_mode": effectiveFundingMode,
    "empty_say": emptySay,
    "exclude_heldout": excludeHeldout,
    "partners": partnerPolicies.mapIt($it),
    "heldout_partner_policies": heldoutPartnersRaw.split(','),
    "focal_seat_mode": focalSeatMode,
    "fixed_focal_seats": fixedFocalSeats,
    "operator_prompt": OperatorPrompt,
    "split_disjoint_verified": true,
    "files": filesObj,
    "train_examples": splitRows["train"].len,
    "validation_examples": splitRows["development"].len,
    "development_examples": splitRows["development"].len,
    "heldout_examples": splitRows["heldout"].len,
    "unique_families": {
      "train": splitFamilies["train"].len,
      "development": splitFamilies["development"].len,
      "heldout": splitFamilies["heldout"].len,
    },
    "families_by_split": splitFamilyLists,
    "split_sha256": splitHashes,
    "runs": runs,
  }) & "\n")
  echo "train=", splitRows["train"].len,
    " development=", splitRows["development"].len,
    " heldout=", splitRows["heldout"].len

when isMainModule:
  let args = commandLineParams()
  if args.len > 0 and args[0] == "--coop":
    runCoopExport(args)
    quit(0)
  if args.len notin [2, 3, 4, 6]:
    quit("usage: export_posttrain OUTPUT GAMES [FIRST_SEED] [VARIANT [PROMPT_VARIANT PROMPT_SEED]]", 1)
  let output = args[0]
  let games = parseInt(args[1])
  let firstSeed = if args.len >= 3: parseInt(args[2]) else: 1
  let variant = if args.len >= 4: args[3] else: Variants[0]
  let configured = promptSelection(if args.len == 6:
    %*{"promptVariant": args[4], "promptSeed": parseInt(args[5])} else: newJObject())
  if configured.selectedVariant in {pvHeldoutBriefing, pvHeldoutReference}:
    raise newException(ValueError, "held-out wording is evaluation-only")
  if games < 10 or firstSeed < 1:
    quit("at least ten games and a positive first seed are required", 1)
  if variant notin Variants:
    quit("unknown variant: " & variant, 1)
  if dirExists(output) or fileExists(output):
    quit("output already exists: " & output, 1)
  createDir(output)
  let sourceRevision = execProcess("git rev-parse HEAD").strip()
  let manifest = parseFile("coworld_manifest_template.json")
  var variantConfig: JsonNode
  for entry in manifest["variants"]:
    if entry["id"].getStr() == variant:
      variantConfig = entry["game_config"]
  doAssert not variantConfig.isNil
  var
    trainRows: seq[string]
    validationRows: seq[string]
    runs = newJArray()
    wordingCounts: array[2, int]
  for seed in firstSeed ..< firstSeed + games:
    var selection = configured
    let partition = ord(seed mod 5 == 0)
    if selection.variant == pvMixed:
      selection.seed += wordingCounts[partition]
    inc wordingCounts[partition]
    var config = defaultGameConfig()
    let runtimeConfig = copy(variantConfig)
    runtimeConfig["tokens"] = newJArray()
    for slot in 0 ..< Seats:
      runtimeConfig["tokens"].add(%("t" & $slot))
    runtimeConfig["seed"] = %seed
    config.update($runtimeConfig)
    var game = initSim(config)
    var rows: seq[string]
    while not game.done:
      let view = game
      var orders: array[Seats, Order]
      for slot in 0 ..< Seats:
        let teacher = scriptedOrder(view, slot, skHauler)
        doAssert teacher.hasOfferKey and teacher.offer.active
        var completion = %*{
          "job": $teacher.job, "eat": $teacher.eat,
          "offer": {
            "give": {"fruit": $teacher.offer.giveFruit,
              "n": teacher.offer.giveN},
            "want": {"fruit": $teacher.offer.wantFruit,
              "n": teacher.offer.wantN}
          },
          "say": teacher.say, "notes": teacher.notes
        }
        if teacher.hasFruit:
          completion["fruit"] = %($teacher.fruit)
        if teacher.hasStall:
          completion["stall"] = %($teacher.stall)
        var parsed = parseOrder(completion, view, slot)
        doAssert parsed.job == teacher.job
        doAssert parsed.eat == teacher.eat
        doAssert parsed.hasFruit == teacher.hasFruit
        doAssert parsed.hasStall == teacher.hasStall
        doAssert parsed.offer == teacher.offer
        doAssert parsed.say == teacher.say
        if teacher.hasFruit:
          doAssert parsed.fruit == teacher.fruit
        if teacher.hasStall:
          doAssert parsed.stall == teacher.stall
        parsed.source = osScripted
        orders[slot] = parsed
        let system = systemPrompt(view, slot, selection)
        let user = userPrompt(view, slot, OperatorPrompt)
        rows.add($(%*{
          "episode_id": "fruit-market-" & variant & "-" & $seed & "-" & $selection.variant & "-" &
            $selection.selectedVariant & "-" & $selection.seed,
          "seed": "fruit-market-" & $seed,
          "prompt_template": selection.promptMetadata(system, user),
          "decision_id": view.round * Seats + slot,
          "prompt": [
            {"role": "system", "content": system},
            {"role": "user", "content": user}
          ],
          "completion": [{"role": "assistant", "content": $completion}],
          "game": "fruit-market",
          "action_schema_revision": "fruit-market-order-v1"
        }))
      game.setRoundOrders(orders)
      game.runRound()
    doAssert game.reason == "complete" and rows.len > 0
    let outcome = game.resultsJson()
    if seed mod 5 == 0:
      validationRows.add(rows)
    else:
      trainRows.add(rows)
    runs.add(%*{"seed": seed, "prompt_selection": selection.selectionMetadata(), "decisions": rows.len,
      "scores": outcome["scores"], "rounds": outcome["rounds"]})
  writeFile(output / "train.jsonl", trainRows.join("\n") & "\n")
  writeFile(output / "validation.jsonl", validationRows.join("\n") & "\n")
  writeFile(output / "manifest.json", pretty(%*{
    "schema_version": 1,
    "game": "fruit-market",
    "variant": variant,
    "source_revision": sourceRevision,
    "teacher": "scripted-hauler",
    "operator_prompt": OperatorPrompt,
    "train_examples": trainRows.len,
    "validation_examples": validationRows.len,
    "runs": runs
  }) & "\n")
  echo "train=", trainRows.len, " validation=", validationRows.len
