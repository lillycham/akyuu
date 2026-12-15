{-# LANGUAGE OverloadedStrings #-}

module MCPTests (mcpTests) where

import Akyuu.Amend (Edit (Replace))
import Akyuu.Check (CheckOptions (hubDegree, nearThreshold), FindingKind (Fork), Severity (Problem), defaultCheckOptions)
import Akyuu.Disabled qualified as Disabled
import Akyuu.Error (AkyuuError (BadField, BadId, NoSuchPrefix, StoreFailed), describe)
import Akyuu.GC (Policy (gracePeriod), defaultPolicy)
import Akyuu.Graph (Edge (Edge), EdgeType (About, Supersedes))
import Akyuu.Id (IdParseError (BadHex), hashBytes, parse, render)
import Akyuu.Levels (LogView (Resolution, Todo), defaultKeep, defaultSize)
import Akyuu.MCP (CallError (BadArguments, UnknownTool), ContextArgs (ctxBudget, ctxCwd, ctxPage, ctxRefs, ctxTier), Draft (Draft), LogArgs (logFull, logLimit, logView), McpConfig (mcpAgent, mcpPlace, mcpPolicyRef), ReplicaCall, ReviewArgs (ReviewArgs), ToolCall (CallAdd, CallAppend, CallCheck, CallCompare, CallContext, CallGet, CallLog, CallNeighbours, CallNote, CallRefList, CallRefSet, CallReview, CallSearch, CallSummarise, CallSupersede, CallUnfold), ToolResult (ToolResult), clientAgent, defaultMcpConfig, firstLine, handleLine, handleMessage, logArgs, maxRequestLine, noContextArgs, parseToolCallFor, runTool, supportedVersions)
import Akyuu.MCP qualified as MCP
import Akyuu.Ops (IdSpec (Full, Prefix), NewMemory (newAboutRefs), SearchMode (Fused, TextOnly), runGC)
import Akyuu.Query (SearchOptions (SearchOptions), defaultSearchOptions)
import Akyuu.Refs (Name, mkName)
import Akyuu.Render (shortId)
import Akyuu.Store (StoreError (NotFound))
import Akyuu.Tier (Place (Place))
import Control.Monad (forM_)
import Data.Aeson (Value (Array, Bool, Null, Number, Object, String), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString.Lazy qualified as BL
import Data.Functor.Identity (runIdentity)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.Maybe (isJust, listToMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import OpsTests (withOpsEnv)
import Support (newMem, nid, right)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?), (@?=))

mcpTests :: TestTree
mcpTests =
  testGroup
    "Akyuu.MCP"
    [ goldenCases,
      ordinaryCases,
      topicSetCases,
      protocolCases,
      toolCallCases,
      runToolCases
    ]

-- tools/list ------------------------------------------------------------

-- | The bytes of tools/list must not change by accident: an MCP client
-- caches the schemas, and a model reads every word of them. Each case is a
-- tool set, with source_show off and on, and the SHA-256 of the JSON that
-- tools/list sends. A change that is intended updates the hash here.
goldenCases :: TestTree
goldenCases =
  testGroup
    "tools/list is stable"
    [ testCase (show set <> (if source then " with source_show" else "")) $ do
        let bytes = A.encode (MCP.toolsForConfig defaultMcpConfig {MCP.mcpToolSet = set, MCP.mcpSource = if source then Just [] else Nothing})
            got = render (hashBytes (BL.toStrict bytes))
        assertBool ("tools/list changed; its hash is now " <> T.unpack got) (got == expected)
    | (set, source, expected) <- golden
    ]
  where
    golden =
      [ (MCP.Ordinary, False, "sha256-6a6233b8518e10713492f480e49f30af8d17d83a29f6e3f0dea63d25b890e4bd"),
        (MCP.Ordinary, True, "sha256-302bda2277b954021a9377364d702b4c999796b02f498195b415bde98f23a2cc"),
        (MCP.Maintenance, False, "sha256-1274d4bb5eaa0e4c8352bb345c048d6b439031361b22c2b7a63c47352446cff8"),
        (MCP.Maintenance, True, "sha256-97d3ba0ed65eb2f10adf9552a97e215b14098a3654b00a4b267a1d3f1115c919"),
        (MCP.Topic, False, "sha256-4bc28665a1ad0dcccaca796c2ec031f9643364ed9cacadd2e55ee9e3650f1e3a"),
        (MCP.Topic, True, "sha256-31f0724612da6b7d5e4a505eedab980b61b64fe665e676f0f3636a83b3f41b43"),
        (MCP.Replicated, False, "sha256-41a23a9fd002cfbf3e28c5c851a373a9ed5638eeec9aa66f25376872384ec7eb"),
        (MCP.Replicated, True, "sha256-41a23a9fd002cfbf3e28c5c851a373a9ed5638eeec9aa66f25376872384ec7eb")
      ]

ordinaryCases :: TestTree
ordinaryCases =
  testGroup
    "ordinary tools"
    [ testCase "ordinary is the default and lists the task tools" $ do
        MCP.mcpToolSet defaultMcpConfig @?= MCP.Ordinary
        let names = [n | t <- MCP.toolsFor MCP.Ordinary, Just (String n) <- [at ["name"] t]]
        Set.fromList names @?= Set.fromList ["context", "search", "get", "log", "unfold", "note", "add", "amend", "supersede"],
      testCase "hidden tools cannot run by name" $ do
        let r = runIdentity (handleMessage defaultMcpConfig (pure . fake) (callReq "ref_list" (object [])))
        errCode r @?= Just (Number (-32602)),
      testCase "ordinary creation requires a ref" $
        legacyCall defaultMcpConfig "add" (args [("kind", "fact"), ("body", "x")])
          @?= Left (BadArguments "The argument 'ref' is missing."),
      testCase "both sets require expected in schemas and parsers" $ do
        sequence_
          [ do
              let cfg = defaultMcpConfig {MCP.mcpToolSet = set}
                  as = args ([("ref", "me/topic")] <> if tool == "supersede" then [("kind", "fact"), ("agent", "me"), ("body", "x")] else [])
              legacyCall cfg tool as @?= Left (BadArguments "The argument 'expected' is missing.")
              let schemas = [rs | t <- MCP.toolsFor set, at ["name"] t == Just (String tool), Just (Array rs) <- [at ["inputSchema", "required"] t]]
              assertBool "schema requires expected" (not (null schemas) && all (elem (String "expected")) schemas)
          | set <- [MCP.Ordinary, MCP.Maintenance],
            tool <- ["supersede", "amend"]
          ],
      testCase "ordinary creation survives GC and stale revisions cannot replace current knowledge" $
        withOpsEnv $ \_ env -> do
          let cfg = defaultMcpConfig {mcpAgent = "test-agent"}
              invoke tool as = do
                c <- right (legacyCall cfg tool (args as))
                runTool cfg env c
          ToolResult first False _ <- invoke "add" [("ref", "me/topic"), ("kind", "fact"), ("body", "tea")]
          ToolResult _ True _ <- invoke "add" [("ref", "me/topic"), ("kind", "fact"), ("body", "duplicate")]
          _ <- right =<< runGC env defaultPolicy {gracePeriod = 0}
          n <- right (mkName "me/topic")
          ToolResult initial False _ <- runTool cfg env (CallGet (Left n))
          assertBool "configured author" ("agent: test-agent" `T.isInfixOf` initial)
          -- expected can be a prefix: the call holds it as it is, and runTool
          -- finds the memory.
          let short = T.take 15 first
              revision = [("ref", "me/topic"), ("expected", String short), ("kind", "fact"), ("agent", "override"), ("body", "tea and coffee")]
          case legacyCall cfg "supersede" (args revision) of
            Right (CallSupersede _ e _) -> e @?= Prefix short
            other -> assertFailure ("not a supersede: " <> show other)
          ToolResult second False _ <- invoke "supersede" revision
          ToolResult _ True _ <- invoke "supersede" [("ref", "me/topic"), ("expected", String first), ("kind", "fact"), ("body", "stale")]
          ToolResult _ True _ <- invoke "amend" [("ref", "me/topic"), ("expected", String first), ("replace", A.toJSON [object ["from" .= ("tea" :: Text), "to" .= ("water" :: Text)]])]
          ToolResult currentText False _ <- runTool cfg env (CallGet (Left n))
          assertBool "current id survives" (("id: " <> second) `T.isPrefixOf` currentText)
          assertBool "current text survives" ("tea and coffee" `T.isSuffixOf` currentText)
          assertBool "explicit author" ("agent: override" `T.isInfixOf` currentText)
    ]

-- Helpers --------------------------------------------------------------

-- A tool runner that runs nothing. It answers with the Show form of the
-- call, so a test can see which call the handler made.
fake :: ToolCall IdSpec -> ToolResult
fake tc = ToolResult (T.pack (show tc)) False Nothing

-- Parse a call of a legacy tool set.
legacyCall :: McpConfig -> Text -> KM.KeyMap Value -> Either CallError (ToolCall IdSpec)
legacyCall = parseToolCallFor

-- Parse a call of the maintenance set, which has every legacy tool.
maintCall :: Text -> KM.KeyMap Value -> Either CallError (ToolCall IdSpec)
maintCall = legacyCall (defaultMcpConfig {MCP.mcpToolSet = MCP.Maintenance})

-- A call that adds a memory, or appends it to a log, with no edges to
-- resolve but its own.
addMem :: NewMemory -> ToolCall IdSpec
addMem m = CallAdd (Draft m [])

appendMem :: Name -> NewMemory -> ToolCall IdSpec
appendMem n m = CallAppend n (Draft m [])

-- The edges of the memory of a call, if it has one.
draftEdgesOf :: ToolCall i -> [(EdgeType, i)]
draftEdgesOf c = case c of
  CallAdd (Draft _ es) -> es
  MCP.CallAddRef _ (Draft _ es) -> es
  _ -> []

-- The whole id that a tool printed.
full :: Text -> IdSpec
full = Full . either (error . show) id . parse

-- Check that the parser of a config knows each tool that tools/list shows,
-- and each argument of its schema.
knownToCall :: McpConfig -> (Text -> KM.KeyMap Value -> Either CallError c) -> IO ()
knownToCall cfg parse' =
  sequence_
    [ check
    | t <- MCP.toolsForConfig cfg,
      Just (String n) <- [at ["name"] t],
      let ks = case at ["inputSchema", "properties"] t of
            Just (Object ps) -> map K.toText (KM.keys ps)
            _ -> [],
      check <- known n : map (takes n) ks
    ]
  where
    known n = case parse' n KM.empty of
      Left (UnknownTool _) -> assertFailure ("tools/call does not know " <> T.unpack n)
      _ -> pure ()
    takes n k = case parse' n (KM.singleton (K.fromText k) Null) of
      Left (BadArguments e) | "has no argument" `T.isInfixOf` e -> assertFailure (T.unpack e)
      _ -> pure ()

-- Answer one message with the fake runner.
answer :: Value -> Maybe Value
answer = runIdentity . handleMessage (defaultMcpConfig {MCP.mcpToolSet = MCP.Maintenance}) (pure . fake)

-- A request with an id, a method and params.
req :: Value -> Text -> Value -> Value
req i m p = object ["jsonrpc" .= ("2.0" :: Text), "id" .= i, "method" .= m, "params" .= p]

-- A tools/call request with id 1.
callReq :: Text -> Value -> Value
callReq n as = req (Number 1) "tools/call" (object ["name" .= n, "arguments" .= as])

-- The short form of an id that a tool printed whole.
shortOf :: Text -> Text
shortOf t = either (error . show) shortId (parse t)

-- Follow a path of keys into a value.
at :: [Text] -> Value -> Maybe Value
at [] v = Just v
at (k : ks) (Object o) = KM.lookup (K.fromText k) o >>= at ks
at _ _ = Nothing

-- The error code of a response.
errCode :: Maybe Value -> Maybe Value
errCode r = r >>= at ["error", "code"]

-- The text and isError of a tool result.
toolOut :: Maybe Value -> Maybe (Value, Value)
toolOut r = do
  v <- r
  Array cs <- at ["result", "content"] v
  t <- case foldr (:) [] cs of
    [c] -> at ["text"] c
    _ -> Nothing
  e <- at ["result", "isError"] v
  pure (t, e)

-- Protocol -------------------------------------------------------------

protocolCases :: TestTree
protocolCases =
  testGroup
    "handleMessage"
    [ testCase "initialize gives back a supported version" $ do
        let r = answer (req (Number 1) "initialize" (object ["protocolVersion" .= ("2025-06-18" :: Text), "capabilities" .= object [], "clientInfo" .= object ["name" .= ("t" :: Text), "version" .= ("1" :: Text)]]))
        (r >>= at ["result", "protocolVersion"]) @?= Just "2025-06-18"
        (r >>= at ["result", "serverInfo", "name"]) @?= Just "akyuu"
        isJust (r >>= at ["result", "capabilities", "tools"]) @?= True
        (r >>= at ["id"]) @?= Just (Number 1),
      testCase "initialize tells a client to read the memory policy first" $ do
        let r = answer (req (Number 1) "initialize" (object ["protocolVersion" .= ("2025-06-18" :: Text)]))
        case r >>= at ["result", "instructions"] of
          Just (String t) -> do
            assertBool "names the policy ref" ("policy/memory" `T.isInfixOf` t)
            assertBool "does not name one agent" (not ("claude" `T.isInfixOf` t))
            assertBool "still explains supersede" ("supersede" `T.isInfixOf` t)
          other -> assertFailure ("expected instructions text, got " <> show other),
      testCase "the policy ref comes from the config" $ do
        let r = runIdentity (handleMessage (defaultMcpConfig {mcpPolicyRef = "team/how-we-remember"}) (pure . fake) (req (Number 1) "initialize" (object [])))
        case r >>= at ["result", "instructions"] of
          Just (String t) -> do
            assertBool "names the configured ref" ("team/how-we-remember" `T.isInfixOf` t)
            assertBool "not the default" (not ("policy/memory" `T.isInfixOf` t))
          other -> assertFailure ("expected instructions text, got " <> show other),
      testCase "initialize with an unknown version offers the newest" $
        (answer (req (Number 1) "initialize" (object ["protocolVersion" .= ("1999-01-01" :: Text)])) >>= at ["result", "protocolVersion"])
          @?= fmap String (listToMaybe supportedVersions),
      testCase "a notification gets no answer" $
        answer (object ["jsonrpc" .= ("2.0" :: Text), "method" .= ("notifications/initialized" :: Text)]) @?= Nothing,
      testCase "an unknown notification gets no answer" $
        answer (object ["jsonrpc" .= ("2.0" :: Text), "method" .= ("notifications/whatever" :: Text)]) @?= Nothing,
      testCase "a response from the client gets no answer" $
        answer (object ["jsonrpc" .= ("2.0" :: Text), "id" .= (5 :: Int), "result" .= object []]) @?= Nothing,
      testCase "ping gives an empty result, with a string id" $ do
        let r = answer (req (String "abc") "ping" (object []))
        (r >>= at ["result"]) @?= Just (object [])
        (r >>= at ["id"]) @?= Just (String "abc"),
      testCase "tools/list lists every tool with a schema" $ do
        let r = answer (req (Number 2) "tools/list" (object []))
        case r >>= at ["result", "tools"] of
          Just (Array ts) -> do
            let names = [n | t <- foldr (:) [] ts, Just (String n) <- [at ["name"] t]]
            Set.fromList names @?= Set.fromList ["add", "get", "supersede", "search", "neighbours", "ref_get", "ref_set", "ref_list", "check", "compare", "review", "context", "append", "log", "amend", "note", "summarise", "unfold"]
            mapM_ (\t -> (at ["inputSchema", "type"] t, isJust (at ["description"] t)) @?= (Just "object", True)) ts
          other -> assertFailure ("no tools: " <> show other),
      testCase "a tool call runs the tool" $ do
        let r = answer (callReq "neighbours" (object ["id" .= render (nid 1)]))
        toolOut r @?= Just (String (T.pack (show (CallNeighbours (Full (nid 1)) :: ToolCall IdSpec))), Bool False),
      testCase "bad arguments give a tool error with the friendly text" $ do
        let r = answer (callReq "neighbours" (object ["id" .= ("sha256-zz" :: Text)]))
        toolOut r @?= Just (String (describe (BadId "sha256-zz" (BadHex "zz"))), Bool True),
      testCase "a missing argument gives a tool error" $
        toolOut (answer (callReq "neighbours" (object [])))
          @?= Just (String "The argument 'id' is missing.", Bool True),
      testCase "an argument that the tool does not have gives a tool error that names the nearest one" $ do
        let callArgs = object ["ref" .= ("me/notes" :: Text), "expect" .= render (nid 1), "kind" .= ("fact" :: Text), "agent" .= ("me" :: Text), "body" .= ("x" :: Text)]
        case toolOut (answer (callReq "supersede" callArgs)) of
          Just (String t, Bool True) -> do
            assertBool (T.unpack t) ("has no argument 'expect' (did you mean 'expected'?)" `T.isInfixOf` t)
            assertBool (T.unpack t) ("Its arguments are: " `T.isInfixOf` t)
          other -> assertFailure ("no tool error: " <> show other),
      testCase "an argument that is far from every name gets no guess" $
        case toolOut (answer (callReq "neighbours" (object ["id" .= render (nid 1), "colour" .= ("blue" :: Text)]))) of
          Just (String t, Bool True) -> assertBool (T.unpack t) (not ("did you mean" `T.isInfixOf` t))
          other -> assertFailure ("no tool error: " <> show other),
      testCase "each tool of tools/list is known to tools/call, with each argument of its schema, in every set" $ do
        sequence_
          [ knownToCall cfg (legacyCall cfg)
          | set <- [MCP.Ordinary, MCP.Maintenance, MCP.Topic],
            let cfg = defaultMcpConfig {MCP.mcpToolSet = set, MCP.mcpSource = Just []}
          ]
        let replicated = defaultMcpConfig {MCP.mcpToolSet = MCP.Replicated}
        knownToCall replicated (parseToolCallFor replicated :: Text -> KM.KeyMap Value -> Either CallError ReplicaCall),
      testCase "an unknown tool gives -32602" $
        errCode (answer (callReq "nope" (object []))) @?= Just (Number (-32602)),
      testCase "tools/call with no params gives -32602" $
        errCode (answer (object ["jsonrpc" .= ("2.0" :: Text), "id" .= (1 :: Int), "method" .= ("tools/call" :: Text)])) @?= Just (Number (-32602)),
      testCase "arguments that are not an object give -32602" $
        errCode (answer (req (Number 1) "tools/call" (object ["name" .= ("ref_list" :: Text), "arguments" .= ([] :: [Int])]))) @?= Just (Number (-32602)),
      testCase "an unknown method gives -32601" $
        errCode (answer (req (Number 1) "resources/list" (object []))) @?= Just (Number (-32601)),
      testCase "a message without jsonrpc 2.0 gives -32600" $
        errCode (answer (object ["id" .= (1 :: Int), "method" .= ("ping" :: Text)])) @?= Just (Number (-32600)),
      testCase "a null id gives -32600" $
        errCode (answer (req Null "ping" (object []))) @?= Just (Number (-32600)),
      testCase "a batch (an array) gives -32600" $
        errCode (answer (A.toJSON [req (Number 1) "ping" (object [])])) @?= Just (Number (-32600)),
      testCase "a line that is not JSON gives -32700 with a null id" $ do
        let r = runIdentity (handleLine defaultMcpConfig (pure . fake) "{not json")
        errCode r @?= Just (Number (-32700))
        (r >>= at ["id"]) @?= Just Null,
      testCase "a blank line gives no answer" $
        runIdentity (handleLine defaultMcpConfig (pure . fake) "  \r") @?= Nothing,
      testCase "every answer is one line of JSON" $ do
        let r = answer (callReq "add" (object ["kind" .= ("fact" :: Text), "agent" .= ("a" :: Text), "body" .= ("two\nlines" :: Text)]))
        fmap (BL.elem 10 . A.encode) r @?= Just False,
      testCase "firstLine splits at the newline and keeps what is behind it" $
        firstLine "one\ntwo\nthree" @?= Just ("one", "two\nthree"),
      testCase "firstLine of a line that ends in a newline" $
        firstLine "one\n" @?= Just ("one", ""),
      testCase "firstLine of an empty first line" $
        firstLine "\nhi" @?= Just ("", "hi"),
      testCase "firstLine of bytes with no newline yet" $
        firstLine "one" @?= Nothing,
      testCase "the request line cap bounds the server, not a real tool call" $ do
        assertBool "cap" (maxRequestLine >= 1024 * 1024 && maxRequestLine <= 64 * 1024 * 1024),
      testCase "readLinesFrom handles exact limit, overflow across chunks, multi-line chunks, and EOF without newline" $ do
        let feed limit chunks = do
              src <- newIORef chunks
              out <- newIORef ([] :: [Either () BL.ByteString])
              let nextChunk = atomicModifyIORef' src $ \cs -> case cs of
                    [] -> ([], "")
                    (c : rest) -> (rest, c)
              MCP.readLinesFrom
                limit
                nextChunk
                (\l -> modifyIORef' out (Right (BL.fromStrict l) :))
                (modifyIORef' out (Left () :))
              reverse <$> readIORef out
        -- Exact limit (4 bytes), overflow in same chunk (5 bytes), multi-line chunk, EOF without newline
        feed 4 ["abcd\n", "abcde\nxy\nz", "w"] >>= (@?= [Right "abcd", Left (), Right "xy", Right "zw"])
        -- Overflow spanning multiple chunks stays aligned on the next line
        feed 4 ["ab", "cd", "e", "fg\nok\n"] >>= (@?= [Left (), Right "ok"])
        -- Multi-chunk line right at limit (4 bytes)
        feed 4 ["a", "b", "c", "d\n"] >>= (@?= [Right "abcd"])
    ]

-- Tool calls -----------------------------------------------------------

args :: [(Text, Value)] -> KM.KeyMap Value
args kvs = KM.fromList [(K.fromText k, v) | (k, v) <- kvs]

ref :: Text -> Name
ref t = either (error . show) id (mkName t)

toolCallCases :: TestTree
toolCallCases =
  testGroup
    "parseToolCallFor"
    [ testCase "add with edges" $
        maintCall "add" (args [("kind", "fact"), ("agent", "claude"), ("body", "hi"), ("about", A.toJSON [render (nid 1)]), ("supersedes", A.toJSON [render (nid 2)])])
          @?= Right (CallAdd (Draft (newMem "fact" "claude" Set.empty "hi") [(About, Full (nid 1)), (Supersedes, Full (nid 2))])),
      testCase "add with about_refs" $
        maintCall "add" (args [("kind", "fact"), ("agent", "claude"), ("body", "hi"), ("about_refs", A.toJSON ["me/topic" :: Text, "me/notes"])])
          @?= Right (CallAdd (Draft (newMem "fact" "claude" Set.empty "hi") {newAboutRefs = Set.fromList [ref "me/topic", ref "me/notes"]} [])),
      testCase "note with about_refs" $
        fmap (\c -> case c of CallNote _ _ (Draft m _) -> newAboutRefs m; _ -> Set.empty) (maintCall "note" (args [("body", "hi"), ("about_refs", A.toJSON ["me/topic" :: Text])]))
          @?= Right (Set.singleton (ref "me/topic")),
      testCase "about_refs refuses a bad ref name" $
        either (const True) (const False) (maintCall "add" (args [("kind", "fact"), ("agent", "claude"), ("body", "hi"), ("about_refs", A.toJSON ["Bad Name" :: Text])]))
          @?= True,
      testCase "add checks the kind" $
        maintCall "add" (args [("kind", "a\nb"), ("agent", "claude"), ("body", "hi")])
          @?= Left (BadArguments (describe (BadField "kind" "a\nb"))),
      testCase "get needs exactly one of id and ref" $ do
        maintCall "get" (args []) @?= Left (BadArguments "Give exactly one of the arguments 'id' and 'ref'.")
        n <- right (mkName "claude/notes")
        maintCall "get" (args [("ref", "claude/notes")]) @?= Right (CallGet (Left n)),
      testCase "search fills in the defaults" $
        maintCall "search" (args [("query", "haskell")]) @?= Right (CallSearch Fused defaultSearchOptions "haskell"),
      testCase "search reads limit, hops and follow" $
        maintCall "search" (args [("query", "x"), ("limit", Number 3), ("hops", Number 0), ("follow", A.toJSON ["about" :: Text])])
          @?= Right (CallSearch Fused (SearchOptions 3 0 (Set.singleton About)) "x"),
      testCase "search refuses a limit of 0 and a fraction" $ do
        maintCall "search" (args [("query", "x"), ("limit", Number 0)]) @?= Left (BadArguments "The argument 'limit' must be at least 1.")
        maintCall "search" (args [("query", "x"), ("hops", Number 1.5)]) @?= Left (BadArguments "The argument 'hops' must be a whole number."),
      testCase "ref_set needs expected or create" $ do
        n <- right (mkName "a")
        maintCall "ref_set" (args [("ref", "a"), ("id", String (render (nid 1)))])
          @?= Left (BadArguments "Give 'expected' (the id that the ref points to now), or 'create': true for a new ref.")
        maintCall "ref_set" (args [("ref", "a"), ("id", String (render (nid 1))), ("create", Bool True)])
          @?= Right (CallRefSet n Nothing (Full (nid 1)))
        maintCall "ref_set" (args [("ref", "a"), ("id", String (render (nid 1))), ("expected", String (render (nid 2)))])
          @?= Right (CallRefSet n (Just (Full (nid 2))) (Full (nid 1))),
      testCase "check fills in the defaults" $
        maintCall "check" (args []) @?= Right (CallCheck defaultCheckOptions [] Nothing),
      testCase "check reads kinds, severity and the options" $
        maintCall "check" (args [("kinds", A.toJSON ["fork" :: Text]), ("severity", "problem"), ("near_threshold", Number 0.5), ("hub_degree", Number 9)])
          @?= Right (CallCheck defaultCheckOptions {nearThreshold = 0.5, hubDegree = 9} [Fork] (Just Problem)),
      testCase "check refuses a kind that does not exist and a threshold above 1" $ do
        maintCall "check" (args [("kinds", A.toJSON ["nope" :: Text])])
          @?= Left (BadArguments "The argument 'kinds' has 'nope', which is not a kind of finding.")
        maintCall "check" (args [("near_threshold", Number 2)])
          @?= Left (BadArguments "The argument 'near_threshold' must be from 0 to 1."),
      testCase "compare needs both ids" $ do
        maintCall "compare" (args [("a", String (render (nid 1))), ("b", String (render (nid 2)))])
          @?= Right (CallCompare (Full (nid 1)) (Full (nid 2)))
        maintCall "compare" (args [("a", String (render (nid 1)))])
          @?= Left (BadArguments "The argument 'b' is missing."),
      testCase "review needs a, b and agent" $ do
        maintCall "review" (args [("a", String (render (nid 1))), ("b", String (render (nid 2))), ("agent", "claude")])
          @?= Right (CallReview (ReviewArgs (Full (nid 1)) (Full (nid 2)) "claude" ""))
        maintCall "review" (args [("a", String (render (nid 1))), ("b", String (render (nid 2)))])
          @?= Left (BadArguments "The argument 'agent' is missing."),
      testCase "append and log read their arguments" $ do
        n <- right (mkName "agent/episodes")
        maintCall "append" (args [("ref", "agent/episodes"), ("kind", "episode"), ("agent", "claude"), ("body", "x")])
          @?= Right (CallAppend n (Draft (newMem "episode" "claude" Set.empty "x") []))
        maintCall "log" (args [("ref", "agent/episodes"), ("limit", Number 3), ("full", Bool True)])
          @?= Right (CallLog (logArgs n) {logLimit = Just 3, logFull = True})
        maintCall "log" (args [("ref", "agent/episodes"), ("todo", Bool True)])
          @?= Right (CallLog (logArgs n) {logView = Todo defaultSize defaultKeep})
        maintCall "log" (args [("ref", "agent/episodes"), ("resolution", Bool True), ("keep", Number 3), ("budget", Number 900)])
          @?= Right (CallLog (logArgs n) {logView = Resolution 3 (Just 900)})
        either (const True) (const False) (maintCall "log" (args [("ref", "agent/episodes"), ("todo", Bool True), ("resolution", Bool True)]))
          @?= True,
      testCase "summarise and unfold read their arguments" $ do
        n <- right (mkName "agent/episodes")
        maintCall "summarise" (args [("ref", "agent/episodes"), ("sources", A.toJSON [render (nid 1), render (nid 2)]), ("agent", "claude"), ("body", "sum")])
          @?= Right (CallSummarise n 1 [Full (nid 1), Full (nid 2)] (newMem "summary" "claude" Set.empty "sum"))
        maintCall "unfold" (args [("id", A.toJSON (render (nid 1)))]) @?= Right (CallUnfold (Full (nid 1))),
      testCase "context reads the tier and the refs" $ do
        maintCall "context" (args []) @?= Right (CallContext noContextArgs)
        n <- right (mkName "claude/projects/x")
        maintCall "context" (args [("tier", "background"), ("refs", A.toJSON ["claude/projects/x" :: Text])])
          @?= Right (CallContext noContextArgs {ctxTier = Just "background", ctxRefs = [n]}),
      testCase "an unknown tool" $
        maintCall "rm" (args []) @?= Left (UnknownTool "rm")
    ]

-- runTool --------------------------------------------------------------

runToolCases :: TestTree
runToolCases =
  testGroup
    "runTool"
    [ testCase "add, ref_set, get by ref and search" $
        withOpsEnv $ \_ env -> do
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "Lilly prefers Haskell"))
          n <- right (mkName "claude/notes")
          ToolResult _ False _ <- runTool defaultMcpConfig env =<< either (assertFailure . show) pure (maintCall "ref_set" (args [("ref", "claude/notes"), ("id", String i), ("create", Bool True)]))
          ToolResult g False _ <- runTool defaultMcpConfig env (CallGet (Left n))
          T.isSuffixOf "\n\nLilly prefers Haskell" g @?= True
          -- The first line is the id that the ref names: the value for expected.
          take 1 (T.lines g) @?= ["id: " <> i]
          ToolResult byId False _ <- runTool defaultMcpConfig env =<< either (assertFailure . show) pure (maintCall "get" (args [("id", String i)]))
          byId @?= g
          ToolResult s False _ <- runTool defaultMcpConfig env (CallSearch Fused defaultSearchOptions "haskell")
          T.isPrefixOf (shortOf i) s @?= True,
      testCase "search text has the same brackets as the CLI" $
        withOpsEnv $ \_ env -> do
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "see [x] and Haskell"))
          ToolResult s False _ <- runTool defaultMcpConfig env (CallSearch Fused defaultSearchOptions "haskell")
          s @?= shortOf i <> "  see \\[x\\] and [Haskell]",
      testCase "a failed operation is a tool error with the CLI text" $
        withOpsEnv $ \_ env -> do
          r <- runTool defaultMcpConfig env (CallGet (Right (Full (nid 7))))
          r @?= ToolResult (describe (StoreFailed (NotFound (nid 7)))) True Nothing,
      testCase "check shows a fork and says when there is nothing" $
        withOpsEnv $ \_ env -> do
          ToolResult none False _ <- runTool defaultMcpConfig env (CallCheck defaultCheckOptions [] Nothing)
          none @?= "No findings."
          ToolResult old False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "the old text"))
          let oldId = either (error . show) id (parse old)
              sup = Set.singleton (Edge Supersedes oldId)
          _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" sup "new one"))
          _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" sup "new two"))
          ToolResult r False _ <- runTool defaultMcpConfig env (CallCheck defaultCheckOptions [Fork] (Just Problem))
          T.isPrefixOf "[problem] fork:" r @?= True,
      testCase "compare says what each memory has alone" $
        withOpsEnv $ \_ env -> do
          ToolResult a False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "Shared one. Mine."))
          ToolResult b False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "Shared one. Yours."))
          let ida = either (error . show) id (parse a)
              idb = either (error . show) id (parse b)
          ToolResult r False _ <- runTool defaultMcpConfig env (CallCompare (Full ida) (Full idb))
          let ls = T.lines r
          assertBool "A alone" ("  - Mine." `elem` ls)
          assertBool "B alone" ("  - Yours." `elem` ls),
      testCase "search names the refs that hold a hit, and ref_list shows the first line" $
        withOpsEnv $ \_ env -> do
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "Lilly likes tea\nand more"))
          n <- right (mkName "claude/tea")
          _ <- runTool defaultMcpConfig env (CallRefSet n Nothing (full i))
          ToolResult s False _ <- runTool defaultMcpConfig env (CallSearch Fused defaultSearchOptions "tea")
          assertBool "held by" ("  held by claude/tea" `elem` T.lines s)
          ToolResult l False _ <- runTool defaultMcpConfig env CallRefList
          l @?= "claude/tea  " <> shortOf i <> "  Lilly likes tea",
      testCase "an id argument is a whole id or a prefix of 8 hex digits or more" $ do
        let i = render (nid 1)
            digits = T.drop 7 i
            neighbours v = maintCall "neighbours" (args [("id", String v)])
        neighbours i @?= Right (CallNeighbours (Full (nid 1)))
        neighbours digits @?= Right (CallNeighbours (Full (nid 1)))
        neighbours (T.take 15 i) @?= Right (CallNeighbours (Prefix (T.take 15 i)))
        neighbours (T.take 8 digits) @?= Right (CallNeighbours (Prefix (T.take 15 i)))
        neighbours (T.take 11 i) @?= Left (BadArguments "'sha256-0101' is too short to name one memory. Give the whole id, or its first 8 or more hex digits.")
        neighbours "sha256-zz" @?= Left (BadArguments (describe (BadId "sha256-zz" (BadHex "zz"))))
        -- The ids in a list are read the same way.
        fmap (map snd . draftEdgesOf) (maintCall "add" (args [("kind", "fact"), ("agent", "a"), ("body", "b"), ("about", A.toJSON [T.take 15 i]), ("refines", A.toJSON [i])]))
          @?= Right [Prefix (T.take 15 i), Full (nid 1)],
      testCase "runTool resolves a prefix, and says when no memory has it" $
        withOpsEnv $ \_ env -> do
          let cfg = defaultMcpConfig {MCP.mcpToolSet = MCP.Maintenance}
              ask v = MCP.answerLine cfg (runTool cfg env) (BL.toStrict (A.encode v))
          ToolResult i False _ <- runTool cfg env (addMem (newMem "fact" "claude" Set.empty "one"))
          ToolResult j False _ <- runTool cfg env (addMem (newMem "fact" "claude" Set.empty "two"))
          let short = T.take 15 i
          got <- ask (callReq "get" (object ["id" .= short]))
          case toolOut got of
            Just (String t, Bool False) -> take 1 (T.lines t) @?= ["id: " <> i]
            other -> assertFailure ("get by prefix: " <> show other)
          -- A prefix without sha256- names it too.
          bare <- ask (callReq "get" (object ["id" .= T.drop 7 short]))
          fmap snd (toolOut bare) @?= Just (Bool False)
          -- The ids of edges and pairs are resolved too.
          added <- ask (callReq "add" (object ["kind" .= ("fact" :: Text), "agent" .= ("a" :: Text), "body" .= ("three" :: Text), "about" .= [short]]))
          case toolOut added of
            Just (String k, Bool False) -> do
              ToolResult g False _ <- runTool cfg env (CallGet (Right (full k)))
              assertBool "the edge has the whole id" (("about: " <> i) `T.isInfixOf` g)
            other -> assertFailure ("add with a prefix: " <> show other)
          reviewed <- ask (callReq "review" (object ["a" .= short, "b" .= T.take 15 j, "agent" .= ("a" :: Text)]))
          toolOut reviewed @?= Just (String ("reviewed " <> i <> " " <> j), Bool False)
          -- No memory has this prefix.
          missing <- ask (callReq "get" (object ["id" .= ("sha256-00000000" :: Text)]))
          toolOut missing @?= Just (String (describe (NoSuchPrefix "sha256-00000000")), Bool True)
          -- Too few digits to look up: the check of the arguments says so.
          few <- ask (callReq "get" (object ["id" .= T.take 11 i]))
          case toolOut few of
            Just (String t, Bool True) -> assertBool (T.unpack t) ("too short" `T.isInfixOf` t)
            other -> assertFailure ("a short prefix: " <> show other),
      testCase "a notification with a bad prefix gets no answer" $
        withOpsEnv $ \_ env -> do
          let note' = BL.toStrict (A.encode (object ["jsonrpc" .= ("2.0" :: Text), "method" .= ("tools/call" :: Text), "params" .= object ["name" .= ("get" :: Text), "arguments" .= object ["id" .= ("sha256-00000000" :: Text)]]]))
          r <- MCP.answerLine defaultMcpConfig (runTool defaultMcpConfig env) note'
          r @?= Nothing,
      testCase "the name of the client becomes an agent name" $ do
        let ini n = BL.toStrict (A.encode (req (Number 1) "initialize" (object ["clientInfo" .= object ["name" .= (n :: Text), "version" .= ("1" :: Text)]])))
        clientAgent (ini "claude-code") @?= Just "claude-code"
        clientAgent (ini "Claude Desktop") @?= Just "claude-desktop"
        clientAgent (ini "") @?= Nothing
        clientAgent "{not json" @?= Nothing,
      testCase "shortId cuts an id to 12 hex digits" $
        shortId (nid 1) @?= T.take 19 (render (nid 1)),
      testCase "lists cut memory ids, and keep a hash in a body whole" $
        withOpsEnv $ \_ env -> do
          let external = "sha256-" <> T.replicate 64 "e"
              body = "zstd " <> external
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty body))
          n <- right (mkName "claude/zstd")
          _ <- runTool defaultMcpConfig env (CallRefSet n Nothing (full i))
          ToolResult s False _ <- runTool defaultMcpConfig env (CallSearch TextOnly defaultSearchOptions "zstd")
          take 1 (T.lines s) @?= [shortOf i <> "  [zstd] " <> external]
          ToolResult l False _ <- runTool defaultMcpConfig env CallRefList
          l @?= "claude/zstd  " <> shortOf i <> "  " <> body
          logRef <- right (mkName "claude/downloads")
          ToolResult e False _ <- runTool defaultMcpConfig env (appendMem logRef (newMem "episode" "claude" Set.empty body))
          ToolResult lg False _ <- runTool defaultMcpConfig env (CallLog (logArgs logRef))
          assertBool "the log line starts with a short id" (shortOf e `T.isPrefixOf` lg)
          assertBool "the log line keeps the hash whole" (external `T.isInfixOf` lg)
          assertBool "no whole memory id in a list" (not (any (`T.isInfixOf` (s <> l <> lg)) [i, e])),
      testCase "a turned-off store answers a tool call before it reads an id prefix" $
        withOpsEnv $ \root env -> do
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "one"))
          ToolResult _ False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "two"))
          Disabled.setDisabled root True
          -- The runner counts its calls. Only it reads the store, prefixes
          -- too, so no call means no read.
          probes <- newIORef (0 :: Int)
          let cfg = defaultMcpConfig {MCP.mcpRoot = Just root}
              run c = modifyIORef' probes (+ 1) >> runTool cfg env c
              ask v = MCP.answerLine cfg run (BL.toStrict (A.encode v))
              off = Just (String (T.pack Disabled.disabledMessage), Bool True)
          -- A prefix of an id that exists, one that no id has, and one that
          -- is too short to look up: each gives only the message.
          forM_ [T.take 15 i, "sha256-00000000", "sha256-"] $ \p -> do
            r <- ask (callReq "get" (object ["id" .= p]))
            toolOut r @?= off
          readIORef probes >>= (@?= 0)
          -- Other messages get their normal answers.
          listed <- ask (req (Number 2) "tools/list" (object []))
          assertBool "tools/list answers" (isJust (listed >>= at ["result", "tools"]))
          noAnswer <- ask (object ["jsonrpc" .= ("2.0" :: Text), "method" .= ("notifications/initialized" :: Text)])
          noAnswer @?= Nothing
          -- Turned on again, the prefix is resolved as before.
          Disabled.setDisabled root False
          r <- ask (callReq "get" (object ["id" .= T.take 15 i]))
          fmap snd (toolOut r) @?= Just (Bool False)
          readIORef probes >>= (@?= 1),
      testCase "amend changes one passage, keeps the edges and moves the ref" $
        withOpsEnv $ \_ env -> do
          ToolResult t False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" Set.empty "target"))
          let tid = either (error . show) id (parse t)
          ToolResult i False _ <- runTool defaultMcpConfig env (addMem (newMem "fact" "claude" (Set.singleton (Edge About tid)) "Lilly likes tea."))
          n <- right (mkName "claude/tea")
          _ <- runTool defaultMcpConfig env (CallRefSet n Nothing (full i))
          call <- either (assertFailure . show) pure (maintCall "amend" (args [("ref", "claude/tea"), ("expected", String i), ("replace", Array (pure (object ["from" .= ("tea" :: Text), "to" .= ("coffee" :: Text)])))]))
          ToolResult new False _ <- runTool defaultMcpConfig env call
          ToolResult g False _ <- runTool defaultMcpConfig env (CallGet (Left n))
          assertBool "new text" ("\n\nLilly likes coffee." `T.isSuffixOf` g)
          assertBool "edge kept" (("about: " <> t) `T.isInfixOf` g)
          assertBool "replaces" (("supersedes: " <> i) `T.isInfixOf` g)
          assertBool "a new memory" (new /= i)
          -- A text that is not there is an error, and the ref stays.
          bad <- either (assertFailure . show) pure (maintCall "amend" (args [("ref", "claude/tea"), ("expected", String new), ("replace", Array (pure (object ["from" .= ("milk" :: Text), "to" .= ("x" :: Text)])))]))
          ToolResult _ True _ <- runTool defaultMcpConfig env bad
          ToolResult g2 False _ <- runTool defaultMcpConfig env (CallGet (Left n))
          g2 @?= g,
      testCase "context adds the refs of a directory, and note goes to its log" $
        withOpsEnv $ \_ env -> do
          let cfg = defaultMcpConfig {mcpPlace = Just (Place "/h" "/h/devel/p/src"), mcpAgent = "me"}
              addRef r t = do
                ToolResult i False _ <- runTool cfg env (addMem (newMem "fact" "claude" Set.empty t))
                n <- right (mkName r)
                _ <- runTool cfg env (CallRefSet n Nothing (full i))
                pure ()
          addRef "claude/profile" "profile text"
          n0 <- right (mkName "claude/long")
          addRef "claude/proj" "project text"
          addRef "policy/tiers" "always: claude/profile\nat ~/devel/p: claude/proj\nlog *: claude/log/general\nlog ~/devel/p: claude/log/p"
          ToolResult c False _ <- runTool cfg env (CallContext noContextArgs)
          assertBool "profile" ("profile text" `T.isInfixOf` c)
          assertBool "project" ("project text" `T.isInfixOf` c)
          ToolResult c2 False _ <- runTool cfg env (CallContext noContextArgs {ctxCwd = Just "/elsewhere"})
          -- With a budget, a memory that does not fit is one line and a pointer.
          addRef "claude/long" (T.replicate 300 "long text ")
          ToolResult c3 False _ <- runTool cfg env (CallContext noContextArgs {ctxRefs = [n0], ctxBudget = Just 700})
          assertBool "under the budget" (T.length c3 <= 700)
          assertBool "points at the next page" ("more on page 2: claude/long" `T.isInfixOf` c3 && not ("long text long text" `T.isInfixOf` c3))
          ToolResult c4 False _ <- runTool cfg env (CallContext noContextArgs {ctxRefs = [n0], ctxBudget = Just 700, ctxPage = Just 2})
          assertBool "page 2 has the long memory, cut" ("== claude/long" `T.isInfixOf` c4 && "Read it with get" `T.isInfixOf` c4 && T.length c4 < 1500)
          ToolResult c5 False _ <- runTool cfg env (CallContext noContextArgs {ctxRefs = [n0], ctxBudget = Just 700, ctxPage = Just 9})
          c5 @?= ""
          assertBool "short memory still in full" ("profile text" `T.isInfixOf` c3)
          assertBool "no project elsewhere" (not ("project text" `T.isInfixOf` c2))
          ToolResult r False _ <- runTool cfg env (CallNote Nothing Nothing (Draft (newMem "note" "" Set.empty "a small thing") []))
          assertBool "named log" ("noted in claude/log/p " `T.isPrefixOf` r)
          ToolResult l False _ <- runTool cfg env =<< either (assertFailure . show) pure (maintCall "log" (args [("ref", "claude/log/p")]))
          assertBool "agent and text" ("me  note  a small thing" `T.isInfixOf` l)
          ToolResult r2 False _ <- runTool cfg env (CallNote (Just "/tmp") (Just "x") (Draft (newMem "note" "" Set.empty "other") []))
          assertBool "default log" ("noted in claude/log/general " `T.isPrefixOf` r2),
      testCase "add with a ref makes the ref, and refuses a ref that exists" $
        withOpsEnv $ \_ env -> do
          c1 <- either (assertFailure . show) pure (maintCall "add" (args [("kind", "fact"), ("agent", "claude"), ("body", "first"), ("ref", "claude/new")]))
          ToolResult i False _ <- runTool defaultMcpConfig env c1
          n <- right (mkName "claude/new")
          ToolResult g False _ <- runTool defaultMcpConfig env (CallGet (Left n))
          assertBool "the ref holds it" ("\n\nfirst" `T.isSuffixOf` g)
          c2 <- either (assertFailure . show) pure (maintCall "add" (args [("kind", "fact"), ("agent", "claude"), ("body", "second"), ("ref", "claude/new")]))
          ToolResult why True _ <- runTool defaultMcpConfig env c2
          assertBool "says to supersede" ("supersede" `T.isInfixOf` why)
          ToolResult s False _ <- runTool defaultMcpConfig env (CallSearch Fused defaultSearchOptions "second")
          s @?= "No matches."
          assertBool "id printed" ("sha256-" `T.isPrefixOf` i),
      testCase "search takes a mode" $ do
        maintCall "search" (args [("query", "x"), ("mode", "text")]) @?= Right (CallSearch TextOnly defaultSearchOptions "x")
        maintCall "search" (args [("query", "x"), ("mode", "fused")]) @?= maintCall "search" (args [("query", "x")])
        assertBool "bad mode" (either (const True) (const False) (maintCall "search" (args [("query", "x"), ("mode", "vibes")]))),
      testCase "an empty search says so" $
        withOpsEnv $ \_ env -> do
          r <- runTool defaultMcpConfig env (CallSearch Fused defaultSearchOptions "nothing")
          r @?= ToolResult "No matches." False Nothing
    ]

-- The topic tool set ---------------------------------------------------

topicCfg :: McpConfig
topicCfg = defaultMcpConfig {MCP.mcpToolSet = MCP.Topic, mcpAgent = "test-agent", mcpPlace = Just (Place "/h" "/h/work")}

toolNames :: MCP.ToolSet -> [Text]
toolNames set = [n | t <- MCP.toolsFor set, Just (String n) <- [at ["name"] t]]

-- Parse a call in the topic set.
topicCall :: Text -> [(Text, Value)] -> Either CallError (ToolCall IdSpec)
topicCall t kvs = legacyCall topicCfg t (args kvs)

topicSetCases :: TestTree
topicSetCases =
  testGroup
    "topic tools"
    [ testCase "the set lists the topic verbs and the three shared tools" $
        Set.fromList (toolNames MCP.Topic) @?= Set.fromList ["recall", "remember", "add_to", "revise", "replace", "note", "context", "log", "unfold"],
      testCase "a tool outside the set cannot run by name" $
        sequence_
          [ errCode (runIdentity (handleMessage topicCfg (pure . fake) (callReq t (object [])))) @?= Just (Number (-32602))
          | t <- ["get", "search", "add", "supersede", "amend", "append", "ref_set", "ref_list", "check"]
          ],
      testCase "no tool but unfold takes an id or an edge kind" $ do
        let propsOf t = [(n, k) | Just (String n) <- [at ["name"] t], Just (Object o) <- [at ["inputSchema", "properties"] t], k <- map K.toText (KM.keys o)]
            banned = ["id", "expected", "supersedes", "derived_from", "refines", "about_refs", "a", "b", "sources"]
        [p | p@(n, k) <- concatMap propsOf (MCP.toolsFor MCP.Topic), k `elem` banned, n /= "unfold"] @?= [],
      testCase "tools/list of the topic set is smaller than that of the ordinary set" $
        (BL.length (A.encode (MCP.toolsFor MCP.Topic)) < BL.length (A.encode (MCP.toolsFor MCP.Ordinary))) @? "the topic set is not smaller",
      testCase "recall wants exactly one of query and topic, and the limit defaults to 5" $ do
        topicCall "recall" [("query", "oven")] @?= Right (MCP.CallRecallQuery "oven" 5)
        topicCall "recall" [("topic", "kitchen/oven"), ("limit", Number 2)] @?= Right (MCP.CallRecallTopic (ref "kitchen/oven"))
        topicCall "recall" [("query", "oven"), ("limit", Number 2)] @?= Right (MCP.CallRecallQuery "oven" 2)
        topicCall "recall" [] @?= Left (BadArguments "Give exactly one of the arguments 'query' and 'topic'.")
        topicCall "recall" [("query", "a"), ("topic", "b")] @?= Left (BadArguments "Give exactly one of the arguments 'query' and 'topic'.")
        topicCall "recall" [("query", "a"), ("limit", Number 0)] @?= Left (BadArguments "The argument 'limit' must be at least 1."),
      testCase "remember defaults the kind, and takes topics that it is about" $ do
        topicCall "remember" [("topic", "kitchen/oven"), ("text", "x")]
          @?= Right (MCP.CallRemember (MCP.RememberArgs (ref "kitchen/oven") "fact" "x" Set.empty))
        topicCall "remember" [("topic", "kitchen/oven"), ("text", "x"), ("kind", "preference"), ("about", A.toJSON ["kitchen/rota" :: Text])]
          @?= Right (MCP.CallRemember (MCP.RememberArgs (ref "kitchen/oven") "preference" "x" (Set.singleton (ref "kitchen/rota")))),
      testCase "a topic that looks like an id prefix is a topic, not an id" $
        topicCall "remember" [("topic", "kitchen/oven"), ("text", "x"), ("about", A.toJSON ["deadbeefcafe" :: Text])]
          @?= Right (MCP.CallRemember (MCP.RememberArgs (ref "kitchen/oven") "fact" "x" (Set.singleton (ref "deadbeefcafe")))),
      testCase "a topic name that is not a ref name is refused" $
        assertBool "bad name" (either (const True) (const False) (topicCall "add_to" [("topic", "Kitchen Oven!"), ("text", "x")])),
      testCase "replace needs the version, and the links are optional" $ do
        topicCall "replace" [("topic", "kitchen/oven"), ("text", "x")] @?= Left (BadArguments "The argument 'version' is missing.")
        topicCall "replace" [("topic", "kitchen/oven"), ("text", "x"), ("version", "0a0b0c0d0e0f")]
          @?= Right (MCP.CallReplace (MCP.ReplaceArgs (ref "kitchen/oven") "0a0b0c0d0e0f" "x" Nothing))
        topicCall "replace" [("topic", "kitchen/oven"), ("text", "x"), ("version", "0a0b0c0d0e0f"), ("about", A.toJSON ([] :: [Text]))]
          @?= Right (MCP.CallReplace (MCP.ReplaceArgs (ref "kitchen/oven") "0a0b0c0d0e0f" "x" (Just Set.empty))),
      testCase "revise needs at least one replacement" $ do
        topicCall "revise" [("topic", "kitchen/oven"), ("replace", A.toJSON ([] :: [Value]))]
          @?= Left (BadArguments "The argument 'replace' needs at least one object with from and to.")
        topicCall "revise" [("topic", "kitchen/oven"), ("replace", A.toJSON [object ["from" .= ("90" :: Text), "to" .= ("60" :: Text)]])]
          @?= Right (MCP.CallRevise (ref "kitchen/oven") [Replace "90" "60"]),
      testCase "an argument that the tool lacks is refused, with its arguments" $
        case topicCall "add_to" [("topic", "kitchen/oven"), ("body", "x")] of
          Left (BadArguments t) -> do
            assertBool "named" ("The tool add_to has no argument 'body'" `T.isInfixOf` t)
            assertBool "lists" ("text" `T.isInfixOf` t && "topic" `T.isInfixOf` t)
          other -> assertFailure (show other),
      testCase "log shows the bodies unless told not to" $ do
        topicCall "log" [("ref", "me/log")] @?= Right (CallLog (logArgs (ref "me/log")) {logFull = True})
        topicCall "log" [("ref", "me/log"), ("full", Bool False)] @?= Right (CallLog (logArgs (ref "me/log"))),
      testCase "note takes text and topics" $
        topicCall "note" [("text", "x"), ("topics", A.toJSON ["kitchen/oven" :: Text])]
          @?= Right (CallNote Nothing Nothing (Draft (newMem "note" "" Set.empty "x") {newAboutRefs = Set.singleton (ref "kitchen/oven")} [])),
      testCase "the instructions of the topic set speak of topics, not of supersede" $ do
        let r = runIdentity (handleMessage topicCfg (pure . fake) (req (Number 1) "initialize" (object [])))
        case r >>= at ["result", "instructions"] of
          Just (String t) -> do
            assertBool "recall" ("recall" `T.isInfixOf` t)
            assertBool "no supersede" (not ("supersede" `T.isInfixOf` t))
            assertBool "old text stays" ("does not delete the old text" `T.isInfixOf` t && "the old text stays" `T.isInfixOf` t)
          other -> assertFailure (show other),
      testCase "remember asks for one topic for each thing that can change on its own" $
        case [d | t <- MCP.toolsFor MCP.Topic, at ["name"] t == Just (String "remember"), Just (String d) <- [at ["description"] t]] of
          [d] -> assertBool "granularity" ("one topic for each fact about a person" `T.isInfixOf` d)
          other -> assertFailure (show other),
      testCase "the verbs work end to end, and no answer shows an id" $
        withOpsEnv $ \_ env -> do
          let call t kvs = do
                c <- either (assertFailure . show) pure (topicCall t kvs)
                ToolResult out failed _ <- runTool topicCfg env c
                assertBool ("no id in: " <> T.unpack out) (not ("sha256-" `T.isInfixOf` out))
                pure (out, failed)
              versionIn out = case [T.drop 9 l | l <- T.lines out, "version: " `T.isPrefixOf` l] of
                (v : _) -> pure v
                [] -> assertFailure ("no version in: " <> T.unpack out)
          (made, madeFailed) <- call "remember" [("topic", "kitchen/oven"), ("text", "The oven is 90 cm.")]
          madeFailed @?= False
          assertBool "made" ("Made topic kitchen/oven." `T.isPrefixOf` made)
          (read1, _) <- call "recall" [("topic", "kitchen/oven")]
          assertBool "text" ("The oven is 90 cm." `T.isInfixOf` read1)
          old <- versionIn read1
          (_, addedFailed) <- call "add_to" [("topic", "kitchen/oven"), ("text", "It has a grill.")]
          addedFailed @?= False
          (revised, revisedFailed) <- call "revise" [("topic", "kitchen/oven"), ("replace", A.toJSON [object ["from" .= ("90 cm" :: Text), "to" .= ("60 cm" :: Text)]])]
          revisedFailed @?= False
          assertBool "shows the changed line" ("The oven is 60 cm." `T.isInfixOf` revised)
          (stale, staleFailed) <- call "replace" [("topic", "kitchen/oven"), ("text", "A rewrite."), ("version", String old)]
          staleFailed @?= True
          assertBool "says the topic changed" ("changed since you read it" `T.isInfixOf` stale)
          (read2, _) <- call "recall" [("topic", "kitchen/oven")]
          current <- versionIn read2
          (_, replacedFailed) <- call "replace" [("topic", "kitchen/oven"), ("text", "The oven is 60 cm. It has a grill."), ("version", String current)]
          replacedFailed @?= False
          (found, _) <- call "recall" [("query", "grill")]
          assertBool "the topic is found" ("topic kitchen/oven" `T.isInfixOf` found)
          -- The hit shows the version, and the agent can rewrite with it.
          let hitVersion = T.takeWhile (/= ';') (T.drop (T.length "(version ") (snd (T.breakOn "(version " found)))
          assertBool ("the hit shows a version: " <> T.unpack found) (T.length hitVersion == 12)
          (_, viaHitFailed) <- call "replace" [("topic", "kitchen/oven"), ("text", "The oven is 60 cm. It has a grill and a fan."), ("version", String hitVersion)]
          viaHitFailed @?= False
          (none, noneFailed) <- call "recall" [("query", "zeppelin")]
          (none, noneFailed) @?= ("No topic matches.", False),
      testCase "a note goes to the log, and a log is refused by the writers" $
        withOpsEnv $ \_ env -> do
          let call t kvs = do
                c <- either (assertFailure . show) pure (topicCall t kvs)
                ToolResult out failed _ <- runTool topicCfg env c
                assertBool ("no id in: " <> T.unpack out) (not ("sha256-" `T.isInfixOf` out))
                pure (out, failed)
          _ <- call "remember" [("topic", "policy/tiers"), ("text", "log *: me/log")]
          noted <- call "note" [("text", "a small thing")]
          noted @?= ("Noted in me/log.", False)
          (why, failed) <- call "add_to" [("topic", "me/log"), ("text", "x")]
          failed @?= True
          assertBool "log" ("is a log" `T.isInfixOf` why)
    ]
