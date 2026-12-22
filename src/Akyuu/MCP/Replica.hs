-- | The replicated tool set: its tools, and how a call runs on a local replica
-- ("Akyuu.Sync.Api").
module Akyuu.MCP.Replica
  ( replicaTools,
    runReplicaTool,
  )
where

import Akyuu.Id qualified as Id
import Akyuu.MCP.Args (Args, CallError (BadArguments), agentArg, asBool, asInt, asList, asText, atLeast, boolSchema, finish, fullIdArg, hasPresent, idSchema, memoryArg, memoryProps, optional', parseId, parseName, plainEdges, refArg, refSchema, required, stringSchema)
import Akyuu.MCP.Config (McpConfig (mcpHome, mcpPolicyRef, mcpTiersRef), isAbsoluteOrTilde, overHttp, sessionCwd)
import Akyuu.MCP.Tool (Tool (Tool), ToolResult (ToolResult))
import Akyuu.Refs (mkName)
import Akyuu.Sync.Api (ReplicaCall (ConfiguredContext, LogAppend, LogLevels, LogRead, LogResolution, LogSummarise, LogTodo, LogUnfold, ResourceRead, ResourceWrite, TopicConflicts, TopicContext, TopicCreate, TopicRead, TopicReplace, TopicResolve, TopicResolveLog, TopicSearch))
import Akyuu.Sync.Api qualified as Api
import Akyuu.Sync.Context qualified as ReplicaContext
import Akyuu.Sync.Logs qualified as ReplicaLogs
import Akyuu.Sync.State (Version, parseVersion)
import Akyuu.Sync.Topics qualified as Topics
import Akyuu.Sync.Types (Action (ClearPin, ClearReview, SetPin, SetReview), Resource (PinResource, ReviewResource), ReviewValue (ReviewValue))
import Akyuu.Tier (defaultTier)
import Control.Monad (unless, when)
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Bifunctor (first)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text.Encoding (decodeUtf8)

-- | The tools of the replicated set, with the default author of a write.
-- Every id must be whole: the set takes no prefixes.
replicaTools :: Bool -> Text -> [Tool ReplicaCall]
replicaTools isHttp author =
  [ Tool "topic_read" "Read a topic with its opaque version and every current head. A conflict has no selected current value." [("ref", refSchema)] ["ref"] $ \args ->
      TopicRead <$> refArg args,
    Tool "topic_create" "Create a topic. Fail if the name exists. The configured author is the default." (("ref", refSchema) : replicaMemoryProps) ["ref", "kind", "body"] $ \args ->
      TopicCreate <$> refArg args <*> memory args,
    Tool "topic_replace" "Replace one resolved topic. Copy the complete version from topic_read as expected. Resolve conflicts first." (("ref", refSchema) : ("expected", versionSchema) : replicaMemoryProps) ["ref", "expected", "kind", "body"] $ \args ->
      TopicReplace <$> refArg args <*> versionArg args <*> memory args,
    Tool
      "topic_resolve"
      "Resolve every current head. Give select for one current memory, or kind and body for a merged memory. Require the complete observed version."
      (("ref", refSchema) : ("expected", versionSchema) : ("select", stringSchema "A complete memory ID from one current head.") : ("as_log", boolSchema ["description" .= ("Resolve a topic and log type conflict to the log. Give kind and body for the episode that follows every log head." :: Text)]) : replicaMemoryProps)
      ["ref", "expected"]
      $ \args -> do
        ref <- refArg args
        expected <- versionArg args
        selected <- optional' args "select" asText "a string" >>= traverse parseId
        asLog <- fromMaybe False <$> optional' args "as_log" asBool "true or false"
        unless (not asLog || selected == Nothing) (Left (BadArguments "Give select or as_log, not both."))
        case selected of
          Nothing -> do
            new <- memory args
            pure (if asLog then TopicResolveLog ref expected new else TopicResolve ref expected (Right new))
          Just digest -> do
            unless
              (all (\(key, _) -> not (hasPresent (K.fromText key) args)) memoryProps)
              (Left (BadArguments "Give select or new memory fields, not both."))
            pure (TopicResolve ref expected (Left digest)),
    Tool "topic_conflicts" "List unresolved topic and type conflicts. Independent log heads are not conflicts." [] [] $
      const (pure TopicConflicts),
    Tool "topic_context" "Read explicit refs from one checkpoint, including missing refs and conflict markers. This experimental tool does not expand configured tiers." [("refs", object ["type" .= ("array" :: Text), "items" .= refSchema, "minItems" .= (1 :: Int)])] ["refs"] $ \args -> do
      refs <- required args "refs" (asList asText) "a list of ref names" >>= traverse parseName
      when (null refs) (Left (BadArguments "Give at least one ref."))
      pure (TopicContext refs),
    Tool
      "configured_context"
      "Read configured policy, tiers, directory refs and bounded log pages from one checkpoint. Unresolved controls suspend configured expansion. Logs retain recent episodes and use older summaries with exact source IDs."
      [("tier", stringSchema "The tier; default always."), ("cwd", stringSchema (if isHttp then "The absolute path of the session directory." else "The session directory.")), ("refs", object ["type" .= ("array" :: Text), "items" .= refSchema]), ("log_page", countSchema 1), ("log_limit", countSchema 1), ("log_keep", countSchema 0), ("log_version", idSchema "The log_version from page one; required for later pages. Restart at page one if a paged log changes.")]
      []
      $ \args -> do
        tier <- optional' args "tier" asText "a string"
        cwd <- optional' args "cwd" asText "a string"
        refs <- fromMaybe [] <$> optional' args "refs" (asList asText) "a list of refs" >>= traverse parseName
        page <- fromMaybe (ReplicaLogs.pageNumber ReplicaLogs.defaultPageOptions) <$> optional' args "log_page" asInt "a whole number"
        limit <- fromMaybe (ReplicaLogs.pageSize ReplicaLogs.defaultPageOptions) <$> optional' args "log_limit" asInt "a whole number"
        keep <- fromMaybe (ReplicaLogs.recentWhole ReplicaLogs.defaultPageOptions) <$> optional' args "log_keep" asInt "a whole number"
        checkpoint <- optional' args "log_version" asText "a complete log version" >>= traverse parseId
        let pages = ReplicaLogs.LogPageOptions page limit keep checkpoint
        first (BadArguments . Topics.describeError) (ReplicaLogs.validatePageOptions pages)
        pure (ConfiguredContext tier cwd refs pages),
    Tool "topic_search" "Search current topic heads by words. A matching conflict includes every alternative. Old and unaccepted objects do not match." [("query", stringSchema "Search words."), ("limit", object ["type" .= ("integer" :: Text), "minimum" .= (1 :: Int), "maximum" .= (100 :: Int)])] ["query"] $ \args -> do
      text <- required args "query" asText "a string"
      limit <- fromMaybe 10 <$> optional' args "limit" asInt "a whole number"
      unless (limit >= 1 && limit <= 100) (Left (BadArguments "limit must be from 1 to 100."))
      pure (TopicSearch text limit),
    Tool "log_read" "Read every log branch once in reverse topological order. Incomplete reads retain a frontier and failures." [("ref", refSchema), ("limit", countSchema 0)] ["ref"] $ \args ->
      LogRead <$> refArg args <*> countArg args "limit" 100 0,
    Tool "log_append" "Append to every observed log head. Copy expected from topic_read or log_read.topic.version. A missing ref starts a log." (("ref", refSchema) : ("expected", versionSchema) : replicaMemoryProps) ["ref", "expected", "kind", "body"] $ \args ->
      LogAppend <$> refArg args <*> versionArg args <*> memory args,
    Tool "log_levels" "Read complete log and summary levels with their source version. Summary generation requires complete history." [("ref", refSchema)] ["ref"] $ \args ->
      LogLevels <$> refArg args,
    Tool "log_summarise" "Append a summary of exact source IDs from the level below. Copy expected from log_levels.version or log_todo.version. Concurrent overlap is valid." ([("ref", refSchema), ("expected", idSchema "The source version."), ("level", countSchema 1), ("sources", object ["type" .= ("array" :: Text), "items" .= idSchema "A complete source ID.", "minItems" .= (2 :: Int)])] <> replicaMemoryProps) ["ref", "expected", "level", "sources", "kind", "body"] $ \args -> do
      name <- refArg args
      expected <- fullIdArg args "expected"
      level <- countArg args "level" 1 1
      ids <- required args "sources" (asList asText) "a list of complete memory IDs" >>= traverse (first (const (BadArguments "sources must be complete memory IDs.")) . Id.parse)
      unless (length ids >= 2 && Set.size (Set.fromList ids) == length ids) (Left (BadArguments "Give two or more distinct summary sources."))
      LogSummarise name expected level ids <$> memory args,
    Tool "log_resolution" "Read a deterministic disjoint summary cover. Raw episodes fill gaps. Keep defaults to 10 recent whole episodes." [("ref", refSchema), ("keep", countSchema 0)] ["ref"] $ \args ->
      LogResolution <$> refArg args <*> countArg args "keep" 10 0,
    Tool "log_todo" "List exact uncovered source batches and a source version for log_summarise. Size defaults to 8 and keep to 10." [("ref", refSchema), ("size", countSchema 2), ("keep", countSchema 0)] ["ref"] $ \args ->
      LogTodo <$> refArg args <*> countArg args "size" 8 2 <*> countArg args "keep" 10 0,
    Tool "log_unfold" "Read the exact direct sources of an accepted summary, without substitution." [("id", idSchema "A complete summary ID.")] ["id"] $ \args ->
      LogUnfold <$> fullIdArg args "id",
    Tool "pin_state" "Read whether a memory is pinned, and its opaque resource version." [("id", idSchema "A complete memory ID.")] ["id"] $ \args ->
      ResourceRead . PinResource <$> fullIdArg args "id",
    Tool "pin_set" "Pin an accepted memory. Copy expected from pin_state.version." [("id", idSchema "A complete memory ID."), ("expected", versionSchema)] ["id", "expected"] $ \args ->
      ResourceWrite <$> versionArg args <*> (SetPin <$> fullIdArg args "id"),
    Tool "pin_clear" "Clear observed pin heads. Unseen concurrent sets survive. Copy expected from pin_state.version." [("id", idSchema "A complete memory ID."), ("expected", versionSchema)] ["id", "expected"] $ \args ->
      ResourceWrite <$> versionArg args <*> (ClearPin <$> fullIdArg args "id"),
    Tool "review_state" "Read all surviving review reasons and the pair's resource version." pairProps ["a", "b"] $ \args ->
      ResourceRead <$> (ReviewResource <$> fullIdArg args "a" <*> fullIdArg args "b"),
    Tool "review_set" "Review two accepted memories as distinct. Copy expected from review_state.version. The configured author is the default." (pairProps <> [("expected", versionSchema), ("agent", stringSchema "The review author."), ("reason", stringSchema "Why the memories are distinct.")]) ["a", "b", "expected", "reason"] $ \args ->
      ResourceWrite <$> versionArg args <*> (SetReview <$> fullIdArg args "a" <*> fullIdArg args "b" <*> (ReviewValue <$> agentArg (Just author) args <*> required args "reason" asText "a string")),
    Tool "review_clear" "Clear observed review heads. Unseen concurrent reasons survive. Copy expected from review_state.version." (pairProps <> [("expected", versionSchema)]) ["a", "b", "expected"] $ \args ->
      ResourceWrite <$> versionArg args <*> (ClearReview <$> fullIdArg args "a" <*> fullIdArg args "b")
  ]
  where
    memory args = finish <$> memoryArg parseId (Just author) args plainEdges
    countSchema lower = object ["type" .= ("integer" :: Text), "minimum" .= (lower :: Int)]
    pairProps = [("a", idSchema "One complete memory ID."), ("b", idSchema "The other complete memory ID.")]
    countArg args key fallback lower = optional' args key asInt "a whole number" >>= atLeast key lower . fromMaybe fallback

-- | The properties of a new memory in the replicated set: its ids are whole.
replicaMemoryProps :: [(Text, Value)]
replicaMemoryProps = map complete memoryProps
  where
    complete (key, schema)
      | key `elem` ["about", "derived_from", "refines"] =
          (key, object ["type" .= ("array" :: Text), "items" .= stringSchema "A complete memory ID. Prefixes are not supported in the replicated tool set."])
      | key == "body" = (key, stringSchema "Nonblank memory text. It can have many lines.")
      | otherwise = (key, schema)

versionSchema :: Value
versionSchema = stringSchema "The complete opaque version from topic_read. It identifies all causal heads, not a memory."

versionArg :: Args -> Either CallError Version
versionArg args = do
  text <- required args "expected" asText "a string"
  first (const (BadArguments "expected must be a complete opaque topic version.")) (parseVersion text)

-- | Run a call of the replicated set against a local replica. The answer is
-- JSON, both as the text and as @structuredContent@.
runReplicaTool :: McpConfig -> Topics.LocalReplica -> ReplicaCall -> IO ToolResult
runReplicaTool cfg local operation = case operation of
  ConfiguredContext _ (Just d) _ _
    | overHttp cfg && not (isAbsoluteOrTilde d) ->
        pure (failure (Topics.InvalidInput "cwd must be an absolute path (starting with '/' or '~')."))
  _ -> either failure (structured False . fst) <$> Api.run (pure settings) local operation
  where
    structured failed payload = ToolResult (decodeUtf8 (BL.toStrict (A.encode payload))) failed (Just payload)
    failure err = structured True (Topics.errorJSON err)
    -- The configured context of the server: its refs, the default tier, and
    -- where it runs.
    settings = do
      policy <- first (const (Topics.InvalidInput "Invalid configured policy ref.")) (mkName (mcpPolicyRef cfg))
      manifest <- first (const (Topics.InvalidInput "Invalid configured tier ref.")) (mkName (mcpTiersRef cfg))
      pure (ReplicaContext.ContextOptions policy manifest defaultTier (mcpHome cfg) (sessionCwd cfg) [] ReplicaLogs.defaultPageOptions)
