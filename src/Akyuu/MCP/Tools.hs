-- | The tools of the ordinary, maintenance and topic sets.
module Akyuu.MCP.Tools
  ( legacyTools,
    sourceShowTool,
  )
where

import Akyuu.Amend qualified as Amend
import Akyuu.Check (CheckOptions (hubDegree, longLog, minWords, nearThreshold), FindingKind, Severity, defaultCheckOptions, kindName, severityName)
import Akyuu.Frontend (defaultLogLimit)
import Akyuu.Graph (EdgeType)
import Akyuu.Levels (LogView (Plain, Resolution, Todo), defaultKeep, defaultSize)
import Akyuu.MCP.Args (CallError (BadArguments), Draft (Draft), aboutRefsArg, agentArg, argError, asBool, asDouble, asInt, asList, asObject, asText, atLeast, boolSchema, check, edgesArg, enumArg, fieldArg, idArg, idSchema, idSpec, idsSchema, intSchema, memoryArg, memoryProps, optIdArg, optional', parseName, plainEdges, refArg, refSchema, refsSchema, replacement, replacementsSchema, required, stringSchema, supersedingEdges)
import Akyuu.MCP.Call (ContextArgs (ContextArgs, ctxBudget, ctxCwd, ctxPage, ctxRefs, ctxTier), LogArgs (LogArgs, logFull, logLimit, logRef, logSince, logView), RememberArgs (RememberArgs, remAbout, remKind, remText, remTopic), ReplaceArgs (ReplaceArgs, repAbout, repText, repTopic, repVersion), ReviewArgs (ReviewArgs, reviewA, reviewAgent, reviewB, reviewNote), ToolCall (CallAdd, CallAddRef, CallAddTo, CallAmend, CallAppend, CallCheck, CallCompare, CallContext, CallGet, CallLog, CallNeighbours, CallNote, CallRecallQuery, CallRecallTopic, CallRefGet, CallRefList, CallRefSet, CallRemember, CallReplace, CallReview, CallRevise, CallSearch, CallSourceShow, CallSummarise, CallSupersede, CallUnfold))
import Akyuu.MCP.Config (ToolSet (Maintenance, Ordinary, Replicated, Topic))
import Akyuu.MCP.Tool (Tool (Tool, toolDescription, toolParse, toolRequired))
import Akyuu.NewMemory (NewMemory (NewMemory, newAboutRefs, newAgent, newBody, newEdges, newKind))
import Akyuu.Ops (IdSpec, SearchMode (Fused, MeaningOnly, TextOnly), parseDuration)
import Akyuu.Query (SearchOptions (SearchOptions, searchFollow, searchHops, searchLimit), defaultSearchOptions)
import Akyuu.Render (edgeName)
import Akyuu.Source qualified as Source
import Control.Monad (when)
import Data.Aeson (object, (.=))
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)

-- | The tools of a set, with the default author of the writes of the
-- ordinary set.
legacyTools :: Bool -> Text -> ToolSet -> [Tool (ToolCall IdSpec)]
legacyTools isHttp author set = case set of
  Maintenance ->
    [ addTool,
      getTool,
      supersedeTool Nothing,
      amendTool,
      searchTool,
      compareTool,
      reviewTool,
      appendTool,
      logTool False,
      summariseTool,
      unfoldTool,
      contextTool isHttp,
      noteTool isHttp,
      neighboursTool,
      refGetTool,
      refSetTool,
      refListTool,
      checkTool
    ]
  -- The ordinary set creates under a new ref only, and takes the server's
  -- name as the author of a write that gives none.
  Ordinary ->
    [ addTool
        { toolDescription = "Create current knowledge under a new ref. The ref is required and must not exist. Use note for an episode and supersede to revise current knowledge. The configured agent is the default author.",
          toolRequired = ["ref", "kind", "body"],
          toolParse = \args -> do
            r <- refArg args
            CallAddRef r <$> memoryArg idSpec (Just author) args supersedingEdges
        },
      getTool,
      (supersedeTool (Just author)) {toolRequired = ["ref", "expected", "kind", "body"]},
      amendTool,
      searchTool,
      logTool False,
      unfoldTool,
      contextTool isHttp,
      (noteTool isHttp) {toolDescription = "Record an episode in the configured log for this directory. The server creates the log if needed and links the episode to its predecessor. Use add or supersede for current knowledge."}
    ]
  -- @log@ shows the bodies unless told not to, so that an agent of the topic
  -- set never needs an id to read an episode.
  Topic -> topicTools isHttp <> [logTool True, unfoldTool, contextTool isHttp]
  Replicated -> []

addTool :: Tool (ToolCall IdSpec)
addTool =
  Tool
    "add"
    "Store a new memory and return its id. Give ref to create a new ref in the same call. Without a ref or another retaining root, GC can delete this memory. Outgoing links do not retain their source. Use supersede to replace current knowledge."
    (memoryProps <> [("supersedes", idsSchema "Memories that this memory replaces. This adds edges only. It moves no ref."), ("ref", stringSchema "A new ref to make for the memory, in the same call (it must not exist). Without it, no ref moves.")])
    ["kind", "agent", "body"]
    $ \args -> do
      m <- memoryArg idSpec Nothing args supersedingEdges
      r <- optional' args "ref" asText "a string" >>= traverse parseName
      pure (maybe (CallAdd m) (`CallAddRef` m) r)

getTool :: Tool (ToolCall IdSpec)
getTool =
  Tool
    "get"
    "Read one memory, by id or by the current value of a ref. Give exactly one of id and ref. The result starts with the line 'id: <id>': the id of the memory read, which is the value for expected in supersede and amend. Then comes the stored file: the headers (kind, created, agent, edges, about-ref links), a blank line, and the body."
    [("id", idSchema "The id of the memory."), ("ref", refSchema)]
    []
    $ \args -> do
      i <- optIdArg args "id"
      r <- optional' args "ref" asText "a string" >>= traverse parseName
      case (i, r) of
        (Just x, Nothing) -> pure (CallGet (Right x))
        (Nothing, Just x) -> pure (CallGet (Left x))
        _ -> Left (BadArguments "Give exactly one of the arguments 'id' and 'ref'.")

-- | @supersede@, with the default author ('Nothing': the agent must give one).
supersedeTool :: Maybe Text -> Tool (ToolCall IdSpec)
supersedeTool author =
  Tool
    "supersede"
    "Replace the complete memory of a ref, including its metadata and links. Return the new id. The server adds a supersedes edge. Require expected: the id from get. If the ref changed, read it again before you revise the text."
    (("ref", refSchema) : ("expected", idSchema "The id that the ref must point to now.") : memoryProps <> [("supersedes", idsSchema "Additional memories that this memory replaces, for example when merging two memories.")])
    ["ref", "expected", "kind", "agent", "body"]
    $ \args -> CallSupersede <$> refArg args <*> idArg args "expected" <*> memoryArg idSpec author args supersedingEdges

amendTool :: Tool (ToolCall IdSpec)
amendTool =
  Tool
    "amend"
    "Change a little of the memory of a ref, without writing the whole text again. Each replacement gives text that occurs once in the memory, and the text to put in its place. A text that is not there, or that occurs more than once, is an error: give more text around it. Append adds text at the end. The kind, the agent and the edges stay, and the ref moves to a new memory that replaces the old one. Use supersede when you change the memory a lot."
    [ ("ref", refSchema),
      ("replace", replacementsSchema),
      ("append", stringSchema "Text to add after the body, on a new line."),
      ("expected", idSchema "The id that the ref must point to now."),
      ("agent", stringSchema "The agent of the new memory. The default is the agent of the old one.")
    ]
    ["ref", "expected"]
    $ \args -> do
      r <- refArg args
      e <- idArg args "expected"
      ag <- optional' args "agent" asText "a string" >>= traverse (fieldArg "agent")
      reps <- fromMaybe [] <$> optional' args "replace" (asList asObject) "a list of objects with from and to" >>= traverse replacement
      app <- optional' args "append" asText "a string"
      pure (CallAmend r e ag (reps <> maybe [] (pure . Amend.Append) app))

searchTool :: Tool (ToolCall IdSpec)
searchTool =
  Tool
    "search"
    "Search the bodies of the memories for words. Each hit is a line with its id and a snippet, best first. Square brackets mark the matching words. A square bracket with a backslash before it is part of the text. 'held by NAME' under a hit means that a ref names it, so it is a current memory. 'superseded by ID' under a hit means that a newer memory replaces it: read the newer one. After 'context:' come the memories near the hits in the graph, and the current memories of the refs that the hits have about-ref links to."
    [ ("query", stringSchema "The words to find. A memory matches if it has all of them."),
      ("limit", intSchema 1 ["default" .= searchLimit defaultSearchOptions, "description" .= ("The most hits to return." :: Text)]),
      ("mode", object ["type" .= ("string" :: Text), "enum" .= (["fused", "text", "meaning"] :: [Text]), "description" .= ("fused (the default): words and meaning together, if a model is set. text: the words only. meaning: by meaning only." :: Text)]),
      ("hops", intSchema 0 ["default" .= searchHops defaultSearchOptions, "description" .= ("How many edges away from a hit the context reaches. 0 gives no context." :: Text)]),
      ( "follow",
        object
          [ "type" .= ("array" :: Text),
            "items" .= object ["type" .= ("string" :: Text), "enum" .= map edgeName [minBound .. maxBound :: EdgeType]],
            "description" .= ("The kinds of edge that the context follows. The default is all kinds." :: Text)
          ]
      )
    ]
    ["query"]
    $ \args -> do
      q <- required args "query" asText "a string"
      limit <- optional' args "limit" asInt "a whole number" >>= atLeast "limit" 1 . fromMaybe (searchLimit defaultSearchOptions)
      hops <- optional' args "hops" asInt "a whole number" >>= atLeast "hops" 0 . fromMaybe (searchHops defaultSearchOptions)
      f <- optional' args "follow" (asList asText) "a list of strings"
      follow <- maybe (pure (searchFollow defaultSearchOptions)) (fmap Set.fromList . traverse (enumArg "follow" "has" ", which is not a kind of edge." edgeNames)) f
      mode <- optional' args "mode" asText "a string" >>= traverse (enumArg "mode" "is" ". Use fused, text or meaning." [("fused", Fused), ("text", TextOnly), ("meaning", MeaningOnly)])
      pure (CallSearch (fromMaybe Fused mode) (SearchOptions limit hops follow) q)
  where
    edgeNames = [(edgeName k, k) | k <- [minBound .. maxBound]]

compareTool :: Tool (ToolCall IdSpec)
compareTool =
  Tool
    "compare"
    "Compare two memories. It shows the refs that hold each one, how much text they share, the sentences that only A has and the sentences that only B has, and whether either can be dropped in favour of the other. Use it before you decide that two memories are duplicates: a memory that has a sentence the other lacks must not be dropped, because that fact is lost. Merge it or keep both."
    [("a", idSchema "The first memory."), ("b", idSchema "The second memory.")]
    ["a", "b"]
    $ \args -> CallCompare <$> idArg args "a" <*> idArg args "b"

reviewTool :: Tool (ToolCall IdSpec)
reviewTool =
  Tool
    "review"
    "Record that two memories are different and that both are true, so that check does not flag the pair again. Use it after you read both memories with compare and decided that neither replaces the other. The record ends by itself if either memory is replaced."
    [ ("a", idSchema "The first memory."),
      ("b", idSchema "The second memory."),
      ("agent", stringSchema "The name of the agent that judged the pair. One line, no space at either end."),
      ("note", stringSchema "A short reason. It can be empty.")
    ]
    ["a", "b", "agent"]
    $ \args -> do
      a <- idArg args "a"
      b <- idArg args "b"
      ag <- agentArg Nothing args
      note <- fromMaybe "" <$> optional' args "note" asText "a string"
      pure (CallReview ReviewArgs {reviewA = a, reviewB = b, reviewAgent = ag, reviewNote = note})

appendTool :: Tool (ToolCall IdSpec)
appendTool =
  Tool
    "append"
    "Add an episode to a log. A log is a ref that names the newest of a chain of memories: each episode points at the one before it, so the whole chain stays in the store. Use it for what happened or was said, which you want to keep and not to replace. The ref is created on the first call. To change what is current about a topic, use supersede instead. An old stretch of a log gets a summary with summarise; the episodes stay."
    [ ("ref", refSchema),
      ("kind", stringSchema "The kind of memory, for example episode. One line, no space at either end."),
      ("agent", stringSchema "The name of the agent that writes the episode. One line, no space at either end."),
      ("body", stringSchema "The text of the episode."),
      ("about", idsSchema "Memories that this episode is about."),
      ("about_refs", refsSchema "Refs that this episode is about. The link follows the ref: it names whatever memory the ref names now, so it does not go stale. Use it for a topic with a ref, and about for one exact memory. Each ref must exist."),
      ("refines", idsSchema "Memories that this episode adds detail to."),
      ("derived_from", idsSchema "Memories that this episode comes from: its evidence. The link to the episode before it is added for you.")
    ]
    ["ref", "kind", "agent", "body"]
    $ \args -> CallAppend <$> refArg args <*> memoryArg idSpec Nothing args plainEdges

-- | @log@, with the default of @full@.
logTool :: Bool -> Tool (ToolCall IdSpec)
logTool fullByDefault =
  Tool
    "log"
    "Read the episodes of a log, newest first: one line each with the id, the time, the agent, the kind and the first line. With full, the bodies too. A last line more: ID says that the log goes on. Use get with an id to read one episode. With todo, the oldest stretches that need a summary (record one with summarise). With resolution, the recent episodes whole and the older ones as their summaries (read the sources of one with unfold)."
    [ ("ref", refSchema),
      ("limit", intSchema 1 ["default" .= defaultLogLimit, "description" .= ("The most episodes to return." :: Text)]),
      ("full", boolSchema []),
      ("since", stringSchema "Only the episodes of the last length of time, for example 1d or 7d. With since, the default limit is 200."),
      ("todo", boolSchema ["description" .= ("List the oldest stretches that need a summary, each with its level and the ids to give to summarise." :: Text)]),
      ("resolution", boolSchema ["description" .= ("Show each older stretch as the highest summary that covers it, and every other episode whole." :: Text)]),
      ("size", intSchema 2 ["default" .= defaultSize, "description" .= ("With todo, the memories that one summary covers." :: Text)]),
      ("keep", intSchema 0 ["default" .= defaultKeep, "description" .= ("The newest episodes that are shown whole and get no summary yet." :: Text)]),
      ("budget", intSchema 200 ["description" .= ("With resolution, the most characters to return. Older episodes with no summary are cut to their first line, then fewer recent ones are whole, until it fits. If it cannot fit, the call fails and says what it needs." :: Text)])
    ]
    ["ref"]
    $ \args -> do
      r <- refArg args
      lim <- optional' args "limit" asInt "a whole number" >>= traverse (atLeast "limit" 1)
      full <- fromMaybe fullByDefault <$> optional' args "full" asBool "true or false"
      since <- optional' args "since" asText "a string" >>= traverse (check . parseDuration)
      todo <- fromMaybe False <$> optional' args "todo" asBool "true or false"
      resolution <- fromMaybe False <$> optional' args "resolution" asBool "true or false"
      size <- optional' args "size" asInt "a whole number" >>= atLeast "size" 2 . fromMaybe defaultSize
      keep <- optional' args "keep" asInt "a whole number" >>= atLeast "keep" 0 . fromMaybe defaultKeep
      budget <- optional' args "budget" asInt "a whole number" >>= traverse (atLeast "budget" 200)
      view <- case (todo, resolution) of
        (True, True) -> Left (BadArguments "Give todo or resolution, not both.")
        (True, False) -> pure (Todo size keep)
        (False, True) -> pure (Resolution keep budget)
        (False, False) -> pure Plain
      pure (CallLog LogArgs {logRef = r, logLimit = lim, logFull = full, logSince = since, logView = view})

summariseTool :: Tool (ToolCall IdSpec)
summariseTool =
  Tool
    "summarise"
    "Record a summary of the oldest stretch of a log that has none. Call log with todo first: it gives the level and the ids of the sources. Read the sources whole (log with full, or get), and write a summary that keeps the decisions, the facts and the names. The summary goes to the log of its level, and the episodes stay."
    [ ("ref", refSchema),
      ("level", intSchema 1 ["default" .= (1 :: Int), "description" .= ("The level of the summary. Level 1 covers episodes, level 2 covers level-1 summaries." :: Text)]),
      ("sources", idsSchema "The memories that the summary covers: the oldest of the level below that no summary covers, as log with todo lists them."),
      ("body", stringSchema "The text of the summary."),
      ("agent", stringSchema "The name of the agent that writes the summary. One line, no space at either end."),
      ("kind", stringSchema "The kind of the summary. The default is summary.")
    ]
    ["ref", "sources", "body", "agent"]
    $ \args -> do
      r <- refArg args
      level <- optional' args "level" asInt "a whole number" >>= atLeast "level" 1 . fromMaybe 1
      ss <- required args "sources" (asList asText) "a list of id strings" >>= traverse idSpec
      k <- fromMaybe "summary" <$> optional' args "kind" asText "a string" >>= fieldArg "kind"
      a <- agentArg Nothing args
      b <- required args "body" asText "a string"
      pure (CallSummarise r level ss NewMemory {newKind = k, newAgent = a, newEdges = Set.empty, newBody = b, newAboutRefs = Set.empty})

unfoldTool :: Tool (ToolCall IdSpec)
unfoldTool =
  Tool
    "unfold"
    "Read the sources of a summary whole, newest first: the exact words that it stands for. Use it before you quote a summary, or when it leaves out a detail you need."
    [("id", idSchema "The id of the summary.")]
    ["id"]
    $ \args -> CallUnfold <$> idArg args "id"

contextTool :: Bool -> Tool (ToolCall IdSpec)
contextTool isHttp =
  Tool
    "context"
    "Read the memories that every session needs, in one call: the profile, the preferences, the policy and the others that the manifest of the store puts in a tier. Call it at the start of work. The text ends with the names of the other refs. Pass refs to add the memories of a project, for example the ref of the project that you work in."
    [ ("tier", stringSchema "The tier to read. The default is always."),
      ("cwd", stringSchema (if isHttp then "The absolute path of the directory that you work in. The manifest can add the refs of a project for a directory." else "The directory that you work in. The default is the directory of the server. The manifest can add the refs of a project for a directory.")),
      ("refs", refsSchema "More refs to read, after the refs of the tier and the directory."),
      ("budget", intSchema 200 ["description" .= ("Split the text into pages of about this many characters and return one page. A memory too long for a page is shown as its first line; read it with get." :: Text)]),
      ("page", intSchema 1 ["description" .= ("The page to return, with budget. The default is 1." :: Text)])
    ]
    []
    $ \args -> do
      t <- optional' args "tier" asText "a string"
      rs <- fromMaybe [] <$> optional' args "refs" (asList asText) "a list of strings"
      c <- optional' args "cwd" asText "a string"
      b <- optional' args "budget" asInt "a whole number" >>= traverse (atLeast "budget" 200)
      p <- optional' args "page" asInt "a whole number" >>= traverse (atLeast "page" 1)
      ns <- traverse parseName rs
      pure (CallContext ContextArgs {ctxTier = t, ctxCwd = c, ctxRefs = ns, ctxBudget = b, ctxPage = p})

noteTool :: Bool -> Tool (ToolCall IdSpec)
noteTool isHttp =
  Tool
    "note"
    "Write down a small thing at once: a fact, a decision, an idea. It is added as an episode to the log that the manifest names for the directory, so you do not choose a ref. Use it freely, as a person uses a notebook. Use append when you know the ref, and add or supersede for a memory that should be current."
    [ ("body", stringSchema "The text of the note."),
      ("kind", stringSchema "The kind of the note. The default is note."),
      ("agent", stringSchema "The name of the agent that writes the note. The default is the name that the server was given."),
      ("cwd", stringSchema (if isHttp then "The absolute path of the directory that you work in. Required so the server knows which log to write to." else "The directory that you work in. The default is the directory of the server.")),
      ("about", idsSchema "Memories that this note is about."),
      ("about_refs", refsSchema "Refs that this note is about. The link follows the ref: it names whatever memory the ref names now, so it does not go stale. Use it for a topic with a ref, and about for one exact memory. Each ref must exist."),
      ("refines", idsSchema "Memories that this note adds detail to."),
      ("derived_from", idsSchema "Memories that this note comes from: its evidence.")
    ]
    (if isHttp then ["body", "cwd"] else ["body"])
    $ \args -> do
      c <- optional' args "cwd" asText "a string"
      k <- fromMaybe "note" <$> optional' args "kind" asText "a string" >>= fieldArg "kind"
      ag <- optional' args "agent" asText "a string" >>= traverse (fieldArg "agent")
      b <- required args "body" asText "a string"
      es <- edgesArg idSpec args plainEdges
      rs <- aboutRefsArg args
      pure (CallNote c ag (Draft NewMemory {newKind = k, newAgent = "", newEdges = Set.empty, newBody = b, newAboutRefs = rs} es))

neighboursTool :: Tool (ToolCall IdSpec)
neighboursTool =
  Tool
    "neighbours"
    "List the edges and the about-ref links of a memory, in both directions. 'out KIND ID' means that this memory points at ID. 'in KIND ID' means that ID points at this memory. 'out about-ref NAME ID' means that this memory is about the ref NAME, which names ID now. 'in about-ref NAME ID' means that ID is about the ref NAME, which names this memory now."
    [("id", idSchema "The id of the memory.")]
    ["id"]
    $ \args -> CallNeighbours <$> idArg args "id"

refGetTool :: Tool (ToolCall IdSpec)
refGetTool =
  Tool
    "ref_get"
    "Read a ref: the id of its current memory. With history, also the older ids, newest first."
    [("ref", refSchema), ("history", boolSchema [])]
    ["ref"]
    $ \args -> CallRefGet <$> refArg args <*> (fromMaybe False <$> optional' args "history" asBool "true or false")

refSetTool :: Tool (ToolCall IdSpec)
refSetTool =
  Tool
    "ref_set"
    "Point a ref at a memory that is in the store, and return the new current id. Give expected (the id that the ref points to now), or create: true for a new ref. The call fails if the ref is not as you expect."
    [ ("ref", refSchema),
      ("id", idSchema "The memory that the ref will point to."),
      ("expected", idSchema "The id that the ref must point to now."),
      ("create", object ["type" .= ("boolean" :: Text), "description" .= ("True to make a new ref. The call fails if the ref exists." :: Text)])
    ]
    ["ref", "id"]
    $ \args -> do
      r <- refArg args
      i <- idArg args "id"
      e <- optIdArg args "expected"
      c <- fromMaybe False <$> optional' args "create" asBool "true or false"
      case (e, c) of
        (Just _, False) -> pure (CallRefSet r e i)
        (Nothing, True) -> pure (CallRefSet r Nothing i)
        (Just _, True) -> Left (BadArguments "Give 'expected' or 'create', not both.")
        (Nothing, False) -> Left (BadArguments "Give 'expected' (the id that the ref points to now), or 'create': true for a new ref.")

refListTool :: Tool (ToolCall IdSpec)
refListTool =
  Tool
    "ref_list"
    "List all refs, one on each line: the name, the id that the ref points to now, and the first line of that memory. Lists show ids cut to 12 digits: any id of 8 digits or more is accepted by the tools, as long as only one memory starts with it."
    []
    []
    (const (pure CallRefList))

checkTool :: Tool (ToolCall IdSpec)
checkTool =
  Tool
    "check"
    "Find memories that need attention, without changing anything. It lists stale links (a memory points at an old version, and the finding names the current one), forks, duplicates, near duplicates, memories that nothing keeps, and hubs. Each finding has a severity (problem, suggestion or info), a reason, and the ids. Read the ids with get, then decide: use supersede for a copy or an old text, and ref_set or add with an edge to fix a link."
    [ ("kinds", object ["type" .= ("array" :: Text), "items" .= object ["type" .= ("string" :: Text), "enum" .= map kindName [minBound .. maxBound :: FindingKind]], "description" .= ("Show only these kinds. The default is all kinds." :: Text)]),
      ("severity", object ["type" .= ("string" :: Text), "enum" .= map severityName [minBound .. maxBound :: Severity], "description" .= ("Show this level or a more serious one. The default is all levels." :: Text)]),
      ("near_threshold", object ["type" .= ("number" :: Text), "minimum" .= (0 :: Int), "maximum" .= (1 :: Int), "default" .= nearThreshold defaultCheckOptions, "description" .= ("The share of text that two memories must have in common to be near duplicates." :: Text)]),
      ("min_words", intSchema 1 ["default" .= minWords defaultCheckOptions, "description" .= ("Minimum word count for near-duplicate checks." :: Text)]),
      ("long_log", intSchema 1 ["default" .= longLog defaultCheckOptions, "description" .= ("A log with more episodes than this is long." :: Text)]),
      ("hub_degree", intSchema 0 ["default" .= hubDegree defaultCheckOptions, "description" .= ("A memory with more links than this is a hub." :: Text)])
    ]
    []
    $ \args -> do
      ks <- fromMaybe [] <$> optional' args "kinds" (asList asText) "a list of strings"
      kinds <- traverse (enumArg "kinds" "has" ", which is not a kind of finding." [(kindName k, k) | k <- [minBound .. maxBound]]) ks
      sev <- optional' args "severity" asText "a string" >>= traverse (enumArg "severity" "is" ". Use problem, suggestion or info." [(severityName s, s) | s <- [minBound .. maxBound]])
      thr <-
        optional' args "near_threshold" asDouble "a number"
          >>= maybe (pure (nearThreshold defaultCheckOptions)) (\x -> if x >= 0 && x <= 1 then Right x else argError "near_threshold" "must be from 0 to 1.")
      hub <- optional' args "hub_degree" asInt "a whole number" >>= atLeast "hub_degree" 0 . fromMaybe (hubDegree defaultCheckOptions)
      minW <- optional' args "min_words" asInt "a whole number" >>= atLeast "min_words" 1 . fromMaybe (minWords defaultCheckOptions)
      longN <- optional' args "long_log" asInt "a whole number" >>= atLeast "long_log" 1 . fromMaybe (longLog defaultCheckOptions)
      pure (CallCheck defaultCheckOptions {nearThreshold = thr, hubDegree = hub, minWords = minW, longLog = longN} kinds sev)

-- | The tool that shows the session that a memory came from. The config
-- offers it, in every tool set but the replicated one, only if the person
-- turned it on: it hands text from the transcripts of one agent to another.
sourceShowTool :: Tool (ToolCall IdSpec)
sourceShowTool =
  Tool
    "source_show"
    "Read the part of an agent session that a memory came from: the records around the time of its pointer, or the range that the pointer names. Use it to check what a note was based on before you rely on it. The id is a pointer, or a memory with a derived_from link to one. A session that is not on this machine gives an error that says so."
    [ ("id", idSchema "The id of a pointer, or of a memory that derives from one."),
      ("before", intSchema 0 ["default" .= (6 :: Int), "description" .= ("How many records to show before the time." :: Text)]),
      ("after", intSchema 0 ["default" .= (2 :: Int), "description" .= ("How many records to show after the time." :: Text)])
    ]
    ["id"]
    $ \args -> do
      let Source.Window defBefore defAfter = Source.defaultWindow
      i <- idArg args "id"
      before <- optional' args "before" asInt "a whole number" >>= atLeast "before" 0 . fromMaybe defBefore
      after <- optional' args "after" asInt "a whole number" >>= atLeast "after" 0 . fromMaybe defAfter
      pure (CallSourceShow i before after)

-- | The tools of the topic set. An agent names topics and writes plain text.
-- It never gives an id. A version, which @recall@ shows, is needed only to
-- rewrite a whole text. The set also has @log@, @unfold@ and @context@
-- ('legacyTools').
topicTools :: Bool -> [Tool (ToolCall IdSpec)]
topicTools isHttp =
  [ Tool
      "recall"
      "Find topics, or read one. With query: search the text. Each hit is a topic with its version and its current text, cut if it is long. With topic: the whole text of the topic, its version, and the topics it links to. Give exactly one of query and topic."
      [ ("query", stringSchema "The words to find. A topic matches if its text has all of them."),
        ("topic", topicSchema "The topic to read."),
        ("limit", intSchema 1 ["default" .= (5 :: Int), "description" .= ("With query, the most topics to return." :: Text)])
      ]
      []
      $ \args -> do
        q <- optional' args "query" asText "a string"
        t <- optional' args "topic" asText "a string" >>= traverse parseName
        limit <- optional' args "limit" asInt "a whole number" >>= atLeast "limit" 1 . fromMaybe 5
        case (q, t) of
          (Just x, Nothing) -> pure (CallRecallQuery x limit)
          (Nothing, Just x) -> pure (CallRecallTopic x)
          _ -> Left (BadArguments "Give exactly one of the arguments 'query' and 'topic'."),
    Tool
      "remember"
      "Make a new topic with its first text. Make one topic for each thing that can change on its own, for example one topic for each fact about a person, and not one topic for the whole person. The topic must not exist: to change one, use add_to, revise or replace. The answer names topics with similar text, in case this repeats one."
      [ ("topic", topicSchema "The new topic, for example kitchen/oven."),
        ("text", stringSchema "What is true about the topic. It can have many lines."),
        ("kind", stringSchema "What the text is, for example fact, preference or decision. The default is fact."),
        ("about", topicsSchema "Topics that this text is about. Each must exist.")
      ]
      ["topic", "text"]
      $ \args -> do
        t <- topicArg args
        k <- fromMaybe "fact" <$> optional' args "kind" asText "a string" >>= fieldArg "kind"
        x <- required args "text" asText "a string"
        a <- topicsArg args "about"
        pure (CallRemember RememberArgs {remTopic = t, remKind = k, remText = x, remAbout = fromMaybe Set.empty a}),
    Tool
      "add_to"
      "Add a line to the end of a topic. Use it for something new about the topic. Other agents can add at the same time: you need no version."
      [("topic", topicSchema "The topic to add to. It must exist."), ("text", stringSchema "The line to add.")]
      ["topic", "text"]
      $ \args -> CallAddTo <$> topicArg args <*> required args "text" asText "a string",
    Tool
      "revise"
      "Change a part of a topic. Each replacement gives text that occurs once in the topic, and the text to put in its place. It applies to the current text of the topic, also if another agent changed it after you read it. A text that is not there, or that occurs more than once, is an error that shows the current text."
      [("topic", topicSchema "The topic to change."), ("replace", replacementsSchema)]
      ["topic", "replace"]
      $ \args -> do
        t <- topicArg args
        rs <- required args "replace" (asList asObject) "a list of objects with from and to"
        when (null rs) (argError "replace" "needs at least one object with from and to.")
        CallRevise t <$> traverse replacement rs,
    Tool
      "replace"
      "Rewrite the whole text of a topic. Give the version that recall showed. If the topic has changed since, nothing is written, and the error shows the current version and text: merge your change into it, and call again. Use revise for a small change."
      [ ("topic", topicSchema "The topic to rewrite."),
        ("version", stringSchema "The version of the topic that you read, as recall showed it."),
        ("text", stringSchema "The new text. It replaces the whole text."),
        ("about", topicsSchema "New links: topics that the new text is about. Each must exist. Leave it out to keep the links.")
      ]
      ["topic", "version", "text"]
      $ \args -> do
        t <- topicArg args
        v <- required args "version" asText "a string"
        x <- required args "text" asText "a string"
        a <- topicsArg args "about"
        pure (CallReplace ReplaceArgs {repTopic = t, repVersion = v, repText = x, repAbout = a}),
    Tool
      "note"
      "Record what happened or was said, in the log for this directory. Use add_to or replace for what is true now."
      [ ("text", stringSchema "The text of the note."),
        ("kind", stringSchema "The kind of the note. The default is note."),
        ("topics", topicsSchema "Topics that the note is about. Each must exist."),
        ("cwd", stringSchema (if isHttp then "The absolute path of the directory that you work in. Required so the server knows which log to write to." else "The directory that you work in. The default is the directory of the server."))
      ]
      (if isHttp then ["text", "cwd"] else ["text"])
      $ \args -> do
        c <- optional' args "cwd" asText "a string"
        k <- fromMaybe "note" <$> optional' args "kind" asText "a string" >>= fieldArg "kind"
        x <- required args "text" asText "a string"
        ts <- fromMaybe Set.empty <$> topicsArg args "topics"
        pure (CallNote c Nothing (Draft NewMemory {newKind = k, newAgent = "", newEdges = Set.empty, newBody = x, newAboutRefs = ts} []))
  ]
  where
    topicSchema d = stringSchema (d <> " A topic name: parts of a-z, 0-9, '-', '_' and '.', joined with '/'.")
    topicsSchema d = object ["type" .= ("array" :: Text), "items" .= topicSchema "A topic.", "description" .= (d :: Text)]
    topicArg args = required args "topic" asText "a string" >>= parseName
    -- Topics are ref names, never ids.
    topicsArg args k = optional' args k (asList asText) "a list of topic names" >>= traverse (fmap Set.fromList . traverse parseName)
