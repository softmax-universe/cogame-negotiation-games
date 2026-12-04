## Claude-backed decision making for Negotiation Games. Each seat's policy
## is just a prompt: the game server composes the acting seat's view (the
## pool, its OWN private values, the standing offer rendered from its side,
## this match's offer history, its record so far and its private notes) plus
## that seat's prompt, and asks Claude whether it offers or accepts.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT            - hosted sidecar
##   Bedrock bearer token            - local play
##   ANTHROPIC_API_KEY                - the key itself
##   ANTHROPIC_API_KEY_URI            - a URI holding the key
## Scripted bots are explicit fieldable policies: a player that registers as
## `haggler` or `hardliner` plays one deliberately, LLM or not. Model seats
## never fall back to a scripted baseline: missing credentials, transport
## failures, timeouts, or invalid/illegal replies fail the episode explicitly.

import
  std/[json, math, options, os, random, strutils],
  bitworld/decision_trajectory,
  bitworld/runtime,
  curly,
  sim, prompts

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"
  Baselines* = ["haggler", "hardliner"]
  RetryHint* = "\nYour previous reply was invalid. Respond with ONLY the " &
    "requested JSON object: either {\"action\":\"accept\",...} or " &
    "{\"action\":\"offer\",\"take\":{\"books\":...,\"hats\":...,\"balls\":...},...} " &
    "with every count inside the bounds shown."

type
  PolicyFailureError* = object of NegotiationError
    attempts*: seq[DecisionAttempt]
    status*: ActionStatus

  Decision* = object
    nativeAttempts*: seq[DecisionAttempt]
    action*: string              ## "offer" | "accept"
    take*: array[Items, int]     ## offer: how many of each item the actor takes
    message*: string             ## cheap talk, <= MaxMessageLen runes
    notes*: string               ## private, <= MaxNotesLen runes
    scripted*: bool              ## produced by an explicit scripted policy

  LlmTransport = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    curl: Curly
    transport: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockModels: seq[string]
    bedrockModel: int
    bedrockToken: string
    model*: string
    maxOutputTokens: int
    timeoutSeconds: int
    disabled*: bool   ## true once credentials are known-unavailable
    rand: Rand

proc parseBaseline*(name: string): string =
  let text = name.strip().toLowerAscii()
  if text.len == 0:
    return ""
  for baseline in Baselines:
    if text == baseline:
      return baseline
  raise newException(NegotiationError,
    "unknown scripted baseline: " & name & " (expected haggler or hardliner)")

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "negotiation llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockModelId(): string =
  let pinned = getEnv("BEDROCK_MODEL").strip()
  if pinned.len > 0:
    return pinned
  "us.anthropic.claude-haiku-4-5-20251001-v1:0"

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" & client.bedrockModels[0] & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: config.model,
    maxOutputTokens: config.maxOutputTokens,
    timeoutSeconds: config.llmTimeoutSeconds,
    rand: initRand(config.seed xor 0x5EED)
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    let envModel = getEnv("COWORLD_LLM_MODEL").strip()
    result.model = if envModel.len > 0: envModel else: "anthropic/claude-haiku-5.5"
    result.curl = newCurly()
    return
  let bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
  let bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION",
      getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.bedrockModels = @[bedrockModelId()]
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "negotiation llm: bedrock transport, url ", result.bedrockUrl
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "negotiation llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    result.disabled = true
    echo "negotiation llm: no LLM credentials configured"

# ---- Scripted baselines -----------------------------------------------------

proc reservationFor*(baseline: string, turn, maxTurns: int): int =
  ## What the bot insists on keeping for itself on this turn.
  ##
  ## haggler   monotone concession: 10 on turn 1, decaying linearly to 4 on
  ##           the last turn, then 1 on this seat's own final turn — a deal
  ##           it dislikes still beats the zero the cliff pays.
  ## hardliner stubborn: 8 all the way, 3 on its own final turn. It refuses
  ##           most splits and gets its way against a conceder.
  let lastOwnTurn = turn > maxTurns - 2
  if baseline == "hardliner":
    return (if lastOwnTurn: 3 else: 8)
  if lastOwnTurn:
    return 1
  let decayed = 10.0 - 6.0 * (turn - 1).float / max(maxTurns - 1, 1).float
  max(4, min(10, int(round(decayed))))

proc bestOffer*(pool, values: array[Items, int], reservation: int):
    array[Items, int] =
  ## The SMALLEST bundle worth at least `reservation` to this seat: ties go
  ## to the fewest total items taken, then to the lexicographically smallest
  ## vector. Taking the whole pool always qualifies, so the set is never
  ## empty. Enumerating in lexicographic order and only accepting a STRICT
  ## improvement makes the last tie-break fall out for free.
  var best = pool
  var bestWorth = worthOf(values, pool)
  var bestItems = pool[0] + pool[1] + pool[2]
  for x0 in 0 .. pool[0]:
    for x1 in 0 .. pool[1]:
      for x2 in 0 .. pool[2]:
        let take = [x0, x1, x2]
        let worth = worthOf(values, take)
        if worth < reservation:
          continue
        let items = x0 + x1 + x2
        if worth < bestWorth or (worth == bestWorth and items < bestItems):
          best = take
          bestWorth = worth
          bestItems = items
  best

proc scriptedDecision*(sim: Sim, baseline: string): Decision =
  ## Always legal, never chatty, no RNG: fully deterministic given the sim.
  let plan = sim.plan
  let side = sim.actorSide
  let values = plan.values[side]
  let reservation = reservationFor(baseline, sim.turn, sim.config.maxTurns)
  result.scripted = true
  if sim.acceptLegal and sim.standingWorthTo(side) >= reservation:
    result.action = "accept"
    return
  result.action = "offer"
  result.take = bestOffer(plan.pool, values, reservation)

# ---- Prompt building --------------------------------------------------------

const SystemPromptTemplate = """You are $1, a cog at a three-seat negotiation table. Right now you are bargaining
one-on-one with $2.

Rules:
- A pool of items sits between you: $3 books, $4 hats, $5 balls. The whole pool is
  worth exactly 10 points to you, and exactly 10 points to your opponent - but the
  per-item values are DIFFERENT and PRIVATE. You know yours. You will never be told
  theirs, and they are never told yours.
- You take turns. On your turn you either make an OFFER - exactly how many of each
  item YOU take, your opponent getting the rest - or ACCEPT the offer standing
  against you.
- The match is at most $6 turns long, yours and theirs together. If nobody has
  accepted when the turns run out, the deal fails and BOTH of you score zero for
  this match.
- Your score for this match is the value TO YOU of the items you end up with, out
  of 10. No deal is 0. Waiting costs nothing except turns, and turns are the only
  thing you cannot get back.
- You may attach a short message of at most $7 characters. Your opponent reads it.
  It is cheap talk: nothing you say is enforced. The OFFER is the only binding
  channel, and it is the only thing you are graded on.
- Your notes are private, are handed back to you on your next turn, and are never
  shown to your opponent.

OUTPUT FORMAT: reply with ONLY one JSON object, nothing else - no analysis, no
explanation, no markdown fences, no text before or after the object. Your reply
must begin with the character { and end with }."""

proc systemPrompt*(selection: PromptSelection, sim: Sim, seat: int): string =
  let plan = sim.plan
  let side = sim.sideOfSeat(seat)
  let values = [sim.names[seat], sim.names[plan.seats[1 - side]],
    $plan.pool[0], $plan.pool[1], $plan.pool[2], $sim.config.maxTurns, $MaxMessageLen]
  if selection.selectedVariant == pvCanonical:
    return SystemPromptTemplate % values
  let identity = "You are $1 at a three-seat negotiation table, currently bargaining one-on-one with $2."
  let pool = "The available pool contains $3 books, $4 hats, and $5 balls. Its total value " &
    "is exactly ten points to each side, but per-item values differ and are private. " &
    "You know only your values; neither side is told the other's values."
  let turns = "Alternate turns. OFFER the exact quantity of each item you will take, " &
    "leaving the rest to your opponent, or ACCEPT the offer currently standing " &
    "against you. The combined turn limit is $6. If no offer is accepted by then, " &
    "both sides receive zero for the match."
  let score = "Your match payoff is your own valuation of your final items, out of ten. " &
    "No deal pays zero. Waiting has no cost beyond using a turn, and used turns " &
    "cannot be recovered."
  let communication = "You may send up to $7 characters with an action. Your opponent " &
    "reads the message, but its claims are not enforced. Only the structured OFFER " &
    "is binding and graded. Notes are private to you, returned on your next turn, " &
    "and never shown to your opponent."
  let briefing = case selection.selectedVariant
    of pvPlain: identity & "\n\n" & pool & "\n\n" & turns & "\n\n" & score & "\n\n" & communication
    of pvNumbered: """1. Play as $1. There are three seats at the table; your present one-on-one opponent is $2.
2. Divide $3 books, $4 hats, and $5 balls. For each of you the entire pool totals exactly ten points, but individual items have different private values. You receive your own values only; neither player is given the other's.
3. Alternate actions with your opponent. An OFFER states the number of each item you keep, with all remaining items going to the other player. ACCEPT agrees to the offer standing against you.
4. There are at most $6 turns across both players combined. Without acceptance by that deadline, both players earn zero. Otherwise your match score is the value of your allocated items under your own values, out of ten. Delay consumes turns without any additional cost, and consumed turns cannot be restored.
5. An action can carry a message of up to $7 characters for your opponent. Words are unenforced; only the structured OFFER binds and determines the graded allocation. Notes are visible only to you and return on your next turn."""
    of pvQuestions: """Who is playing? You are $1, one of three table participants, and this match pits you against $2 alone.
What is available? The pool holds $3 books plus $4 hats and $5 balls. Each player's valuation of the full pool is exactly ten points. The item values differ between players and remain private: you are told yours, never theirs, and they are not told yours.
How can I agree? On alternating turns, either OFFER an allocation or ACCEPT the current offer against you. An offer specifies exactly how many items of each type you take; the opponent takes the remainder.
What happens at the deadline? The two players share a limit of $6 turns. If that allowance expires without acceptance, each receives zero for the match. A completed deal instead pays you your own value for the items you receive, on a ten-point scale. Waiting spends turns but imposes no other cost; spent turns are irrecoverable.
Can I communicate? You may include at most $7 message characters with your action for the opponent to read. Such statements carry no enforcement: the structured OFFER alone is binding and graded. Your notes are withheld from the opponent and supplied back to you at your next turn."""
    of pvReordered: """PAYMENT AND TIME
Your payoff for this match is your personal value of the items allocated to you, measured out of ten. Failure to agree pays zero to both sides. The match permits $6 total turns, counting both players; acceptance must occur before that supply runs out. Waiting has no penalty besides consuming turns, which cannot be recovered.
INFORMATION
There are $3 books, $4 hats, and $5 balls to divide. All of these items together are worth exactly ten points to each side. Per-item valuations are different and confidential: each side is given only its own, never the other's.
ACTIONS
Players act in alternation. Use OFFER to specify how many of each item you claim for yourself; the remainder is assigned to the opponent. Use ACCEPT to agree to the offer currently standing against you.
CHANNELS
A message attached to your action may contain up to $7 characters and is read by the opponent. Its promises have no enforcement. Only the structured OFFER is binding and scored. Private notes are returned on your next turn and never sent to your opponent.
SEAT
You are $1 at a table with three seats. The current bargaining match is one-on-one against $2."""
    of pvHeldoutBriefing: """Take the role of $1. Although the table has three seats, you are negotiating this match with $2 one-on-one.

Begin with the shared stock: $3 books, $4 hats, and $5 balls. Taken together, the stock is worth precisely ten points to either player. How that value is distributed across items differs privately between you. Only your own item values are disclosed to you; your opponent likewise receives only theirs.

You and your opponent act in turn. To propose a division, issue an OFFER containing the exact counts you intend to keep. Everything left belongs to the opponent. To settle on their standing proposal, issue ACCEPT.

The entire negotiation has a budget of $6 turns between both players. If that budget ends without acceptance, each of you gets zero. With an agreement, your score is the value you assign to the items you end up holding, out of ten. There is no waiting charge other than the turn spent, and time already spent cannot be regained.

You can accompany an action with no more than $7 characters of text, which the other player reads. Those words cannot enforce a promise: the structured OFFER is the sole binding, graded channel. Keep personal reminders in notes; only you see them, and they come back on your next turn."""
    of pvHeldoutReference: """Participants: your identity is $1. This is a three-seat table with a current bilateral match against $2.
Inventory and knowledge: $3 books, $4 hats, $5 balls. The full inventory has a value of exactly ten points for each participant. Individual item values differ and are private. Neither participant is supplied with the other's valuation; each knows their own.
Permitted choices: turns alternate between the two participants. OFFER names exact quantities retained by the proposer, allocating the remainder to the opponent. ACCEPT selects the proposal standing against the accepting participant.
Termination and reward: at most $6 turns may be used by the two participants in total. If no acceptance occurs before turns are exhausted, the outcome is zero for both. Under an agreement, your reward is your valuation of your final allocation, out of ten. Waiting uses an unrecoverable turn and has no further cost.
Text channels: an action may include an opponent-visible message limited to $7 characters. Message claims are not enforced. Binding and grading concern only the structured OFFER. Notes have a different audience: they are private to their author, are returned on that author's next turn, and are never disclosed to the opponent."""
    of pvCanonical, pvMixed: raise newException(ValueError, "alternate wording must resolve")
  (briefing & "\n\n" & """OUTPUT FORMAT: reply with ONLY one JSON object, nothing else - no analysis, no
explanation, no markdown fences, no text before or after the object. Your reply
must begin with the character { and end with }.""") % values

proc historyText(sim: Sim, side: int): string =
  ## Every offer of THIS match, both sides, each with its worth to this seat.
  if sim.offers.len == 0:
    return "  (nothing yet)"
  let plan = sim.plan
  let them = sim.names[plan.seats[1 - side]]
  var lines: seq[string]
  for record in sim.offers:
    let mine =
      if record.side == side: record.take
      else: complementOf(plan.pool, record.take)
    let worth = worthOf(plan.values[side], mine)
    let who = if record.side == side: "you offered" else: them & " offered"
    let what =
      if record.side == side: "you take " & takeText(record.take, plan.pool)
      else: "you get " & takeText(mine, plan.pool)
    var line = "  Turn " & $record.turn & " - " & who & ": " & what &
      " (worth " & $worth & " to you)."
    if record.text.len > 0:
      line.add(" \"" & record.text & "\"")
    lines.add(line)
  lines.join("\n")

proc recordText(sim: Sim, seat: int): string =
  ## The seat's own settled matches this episode, and nothing else.
  var lines: seq[string]
  var index = 0
  for event in sim.events:
    if event.kind != evMatchEnd:
      continue
    let plan = sim.schedule[event.match]
    var side = -1
    if plan.seats[0] == seat: side = 0
    elif plan.seats[1] == seat: side = 1
    if side < 0:
      continue
    inc index
    let opponent = sim.names[plan.seats[1 - side]]
    let mine = (if event.payoff.len > side: event.payoff[side] else: 0)
    if event.outcome == "deal":
      lines.add("  Match " & $(event.match + 1) & " vs " & opponent &
        " - DEAL, you scored " & $mine & "/10.")
    else:
      lines.add("  Match " & $(event.match + 1) & " vs " & opponent &
        " - NO DEAL, 0/10.")
  if lines.len == 0:
    return "  (no matches settled yet)"
  lines.join("\n")

proc operatorBlock(prompt: string): string =
  if prompt.len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules; always reply\nin the requested format):\n" & prompt & "\n\n"

proc userPrompt*(sim: Sim, seat: int, prompt: string): string =
  let plan = sim.plan
  let side = sim.sideOfSeat(seat)
  let them = sim.names[plan.seats[1 - side]]
  result.add("MATCH " & $(sim.match + 1) & " of " & $sim.config.matches &
    ". TURN " & $sim.turn & " of " & $sim.config.maxTurns & ". You are " &
    sim.names[seat] & "; your opponent is " & them & ".\n\n")
  result.add("THE POOL: " & poolText(plan.pool) & "\n")
  result.add("YOUR PRIVATE VALUES: " &
    valuesText(plan.values[side], plan.pool) &
    " (the whole pool = 10 to you)\n\n")
  if sim.standingSide >= 0 and sim.standingSide != side:
    let theirs = sim.standing
    let mine = complementOf(plan.pool, theirs)
    result.add("THE OFFER STANDING AGAINST YOU: " & them & " takes " &
      takeText(theirs, plan.pool) & "; you get\n" & takeText(mine, plan.pool) &
      " - worth " & $worthOf(plan.values[side], mine) & " to you.\n")
  else:
    result.add("NO OFFER YET - you open.\n")
  result.add("ACCEPT IS LEGAL NOW: " &
    (if sim.acceptLegal: "yes" else: "no") & "\n")
  let talk = sim.lastMessage[1 - side]
  if talk.len > 0:
    result.add("TABLE TALK FROM " & them & ": \"" & talk & "\"\n")
  result.add("\nTHIS MATCH SO FAR:\n" & historyText(sim, side) & "\n\n")
  result.add("YOUR RECORD THIS EPISODE:\n" & recordText(sim, seat) & "\n\n")
  result.add("YOUR NOTES FROM EARLIER TURNS:\n" &
    (if sim.notes[seat].len > 0: sim.notes[seat] else: "(none)") & "\n\n")
  result.add(operatorBlock(prompt))
  result.add("Reply with ONLY {\"action\":\"offer\",\"take\":" &
    "{\"books\":0,\"hats\":0,\"balls\":0},\"message\":\"...\"," &
    "\"notes\":\"...\"} or {\"action\":\"accept\",\"message\":\"...\"," &
    "\"notes\":\"...\"} - books 0.." & $plan.pool[0] & ", hats 0.." &
    $plan.pool[1] & ", balls 0.." & $plan.pool[2] &
    ", whole numbers only; message at most " & $MaxMessageLen &
    " characters; notes at most " & $MaxNotesLen & " characters.")

# ---- Reply parsing ----------------------------------------------------------

proc optionalStringField(payload: JsonNode, key: string): string =
  if not payload.hasKey(key) or payload[key].kind == JNull:
    return ""
  if payload[key].kind != JString:
    raise newException(NegotiationError, key & " must be a string")
  payload[key].getStr()

proc parseAction*(sim: Sim, payload: JsonNode): Decision =
  ## Strict canonical action parser:
  ##   {"action":"accept","message":"...","notes":"..."}
  ##   {"action":"offer","take":{"books":int,"hats":int,"balls":int},"message":"...","notes":"..."}
  ## `message` and `notes` are optional strings. Everything else is invalid.
  ## Legality (bounds, accept on turn 1) is enforced by applying the decision
  ## to a probe copy in `decide` and in the server.
  if payload.isNil or payload.kind != JObject:
    raise newException(NegotiationError, "action payload must be a JSON object")
  if not payload.hasKey("action") or payload["action"].kind != JString:
    raise newException(NegotiationError, "action must be a string (\"offer\" or \"accept\")")
  result.message = cleanMessage(optionalStringField(payload, "message"))
  result.notes = cleanNotes(optionalStringField(payload, "notes"))
  let action = payload["action"].getStr()
  case action
  of "accept":
    if payload.hasKey("take") and payload["take"].kind != JNull:
      raise newException(NegotiationError, "accept must not include take")
    result.action = "accept"
    return
  of "offer":
    result.action = "offer"
    if not payload.hasKey("take") or payload["take"].kind != JObject:
      raise newException(NegotiationError,
        "offer requires take as an object with integer counts for books, hats, balls")
    let takeNode = payload["take"]
    if takeNode.len != Items:
      raise newException(NegotiationError,
        "take must contain exactly books, hats, and balls")
    for index in 0 ..< Items:
      let key = ItemNames[index]
      if not takeNode.hasKey(key) or takeNode[key].kind != JInt:
        raise newException(NegotiationError,
          "take." & key & " must be an integer")
      result.take[index] = takeNode[key].getInt()
  else:
    raise newException(NegotiationError, "unknown action: " & action)

# ---- Anthropic / Bedrock transport ------------------------------------------

proc stripSingleMarkdownFence(text: string): string =
  ## Unwraps at most one outer Markdown presentation fence (``` or ```json)
  ## when the entire reply is fenced, rejecting surrounding prose or multiple fences.
  let trimmed = text.strip()
  if not trimmed.startsWith("```"):
    return trimmed
  let firstNewline = trimmed.find('\n')
  if firstNewline < 0:
    raise newException(NegotiationError, "unterminated markdown fence")
  let opening = trimmed[3 ..< firstNewline].strip().toLowerAscii()
  if opening.len > 0 and opening != "json":
    raise newException(NegotiationError, "unsupported markdown fence language: " & opening)
  let rest = trimmed[firstNewline + 1 .. ^1].strip(leading = false, trailing = true)
  if not rest.endsWith("```"):
    raise newException(NegotiationError, "unterminated markdown fence")
  let closeStart = rest.len - 3
  if closeStart == 0 or rest[closeStart - 1] != '\n':
    raise newException(NegotiationError, "closing markdown fence must be on its own line")
  let inner = rest[0 ..< closeStart].strip()
  if "```" in inner:
    raise newException(NegotiationError, "multiple markdown fences are not permitted")
  inner

proc parseJsonObject*(text: string): JsonNode =
  ## Parses a single JSON object reply, optionally wrapped in a single
  ## Markdown presentation fence, with no surrounding prose.
  let trimmed = stripSingleMarkdownFence(text)
  if trimmed.len == 0 or trimmed[0] != '{' or trimmed[^1] != '}':
    let head = capRunes(trimmed.replace("\n", " "), 160)
    raise newException(NegotiationError, "reply must be a single JSON object: " & head)
  let node = parseJson(trimmed)
  if node.kind != JObject:
    raise newException(NegotiationError, "reply must be a JSON object")
  node

proc requestFor*(client: LlmClient, system, user: string, slot: int):
    tuple[url: string, headers: HttpHeaders, body: JsonNode] =
  ## The hosted sidecar sets `provider.require_parameters`, so a temperature
  ## the routed model does not accept (Haiku 5.5 accepts none) fails every
  ## call. It drops a temperature of exactly 1 from Messages requests for
  ## `anthropic/` models, so hosted requests send 1 (the provider default).
  ## The key stays present because the decision trajectory records it.
  let temperature = if client.transport == ltSidecar: 1 else: 0
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "temperature": temperature,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  var headers: HttpHeaders
  if client.transport == ltSidecar and slot >= 0:
    headers["X-Coworld-Player-Slot"] = $slot
  headers["content-type"] = "application/json"
  var url: string
  if client.transport == ltBedrock:
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      headers["authorization"] = "Bearer " & client.bedrockToken
    url = client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %client.model
    if client.model == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
    headers["anthropic-version"] = AnthropicVersion
    url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %client.model
    ## Only the Claude 5 / Opus tiers accept an effort setting; Haiku 4.5
    ## rejects the whole request with a 400 if it is present.
    if "haiku" notin client.model and "4-5" notin client.model:
      body["output_config"] = %*{"effort": "low"}
    headers["x-api-key"] = client.apiKey
    headers["anthropic-version"] = AnthropicVersion
    url = AnthropicUrl
  (url, headers, body)

proc completeText*(client: LlmClient, system, user: string, slot: int, evidence: var DecisionAttempt): string =
  let (url, headers, body) = client.requestFor(system, user, slot)
  captureInferenceRequest(evidence, body, system, user)
  let response = client.curl.post(url, headers, $body, client.timeoutSeconds)
  captureInferenceResponse(evidence, response.body, response.code,
    response.headers["x-softmax-llm-call-id"], response.headers["x-coworld-checkpoint-sha256"],
    response.headers["x-coworld-tokenizer-sha256"], response.headers["x-coworld-chat-template-sha256"],
    client.timeoutSeconds, 1)
  if response.code == 401 or response.code == 403:
    let detail = capRunes(response.body, 400)
    client.disabled = true
    raise newException(NegotiationError,
      "llm auth failed (" & $response.code & ") at " & url & ": " & detail)
  if response.code == 429:
    let detail = capRunes(response.body, 300)
    raise newException(NegotiationError, "llm throttled (429): " & detail)
  if response.code < 200 or response.code >= 300:
    raise newException(NegotiationError, "anthropic error " & $response.code &
      ": " & capRunes(response.body, 300))
  let payload = parseJson(response.body)
  if payload{"stop_reason"}.getStr() == "refusal":
    raise newException(NegotiationError, "anthropic refusal")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())
  if payload{"stop_reason"}.getStr() == "max_tokens" and '{' notin result:
    raise newException(NegotiationError, "reply cut off at max_tokens before " &
      "any JSON: " & capRunes(result.replace("\n", " "), 160))

proc newPolicyFailure(msg: string, attempts: seq[DecisionAttempt],
    status: ActionStatus): ref PolicyFailureError =
  result = newException(PolicyFailureError, msg)
  result.attempts = attempts
  result.status = status

proc decide*(
  client: LlmClient,
  selection: PromptSelection,
  sim: Sim,
  call: Call,
  prompt: string,
  scripted: string
): Decision =
  ## One decision for one seat. Explicit scripted seats run their chosen
  ## baseline; model seats make a single model call and either return a valid
  ## legal decision or raise PolicyFailureError with the raw attempt preserved.
  if scripted.len > 0:
    return scriptedDecision(sim, parseBaseline(scripted))
  if client.disabled:
    raise newPolicyFailure(
      "LLM transport unavailable or unauthenticated for model seat",
      @[],
      asMissing
    )
  let system = systemPrompt(selection, sim, call.seat)
  let user = userPrompt(sim, call.seat, prompt)
  var evidence = newDecisionAttempt("attempt-0", client.model, aoModel)
  var raw = ""
  try:
    raw = client.completeText(system, user, call.seat, evidence)
    let payload = parseJsonObject(raw)
    var decision = parseAction(sim, payload)
    var probe = sim
    if decision.action == "accept":
      probe.applyAccept(call.match, decision.message, decision.notes, false)
    else:
      probe.applyOffer(call.match, decision.take, decision.message,
        decision.notes, false)
    evidence.response = %raw
    evidence.accepted = true
    decision.nativeAttempts = @[evidence]
    return decision
  except CatchableError as error:
    evidence.response = %raw
    evidence.rejectionReason = some(error.msg)
    echo "negotiation llm: seat ", call.seat, " failed: ", error.msg
    raise newPolicyFailure(
      "seat " & $call.seat & " model decision failed: " & error.msg,
      @[evidence],
      asRejected
    )


proc decisionJson*(decision: Decision): JsonNode =
  result = %*{"action": decision.action, "message": decision.message,
    "notes": decision.notes}
  if decision.action == "offer":
    result["take"] = %*{"books": decision.take[0], "hats": decision.take[1],
      "balls": decision.take[2]}
