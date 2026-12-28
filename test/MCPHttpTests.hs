{-# LANGUAGE OverloadedStrings #-}

module MCPHttpTests (mcpHttpTests) where

import Akyuu.Cache (cachedIds)
import Akyuu.Cache qualified as Cache
import Akyuu.Config (loadConfigWithEnv)
import Akyuu.MCP (McpConfig (mcpAgent, mcpHome, mcpToolSet, mcpTransport), ToolCall, ToolResult (ToolResult), ToolSet (Replicated), Transport (Http), defaultMcpConfig, maxRequestLine, runTool)
import Akyuu.MCP.Http (Session (Session), application, decodeSessionId, encodeSessionId, routesFor)
import Akyuu.MCP.Pool (Lane (Checking, Reading, Writing), Pool, drain, runPooled, withPool, withSlot)
import Akyuu.Ops (Env (envCache, envConfig, envOutside, envStore), IdSpec)
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (MVar, isEmptyMVar, modifyMVar, newEmptyMVar, newMVar, putMVar, readMVar, takeMVar)
import Control.Exception (SomeException, throwIO, try)
import Control.Monad (forM, when)
import Data.Aeson (Value (Array, Bool, Number, Object, String), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isPrefixOf)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Network.HTTP.Types (Header, Method, statusCode)
import Network.Wai (RequestBodyLength (ChunkedBody, KnownLength), defaultRequest)
import Network.Wai qualified as Wai
import Network.Wai.Internal (Response (ResponseBuilder), ResponseReceived (ResponseReceived))
import OpsTests (withOpsEnv)
import Support (at, right)
import System.Directory (listDirectory)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString)
import System.IO.Temp (withSystemTempDirectory)
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

mcpHttpTests :: TestTree
mcpHttpTests =
  testGroup
    "Akyuu.MCP.Http"
    [ sessionCases,
      headerCases,
      protocolCases,
      storeCases,
      poolCases
    ]

-- Helpers ---------------------------------------------------------------

data RawResp = RawResp
  { rrStatus :: Int,
    rrHeaders :: [Header],
    rrBody :: BL.ByteString
  }

runApp :: Wai.Application -> Method -> [Text] -> [Header] -> ByteString -> IO RawResp
runApp app meth path hdrs body = do
  chunksRef <- newIORef (if BS.null body then [] else [body])
  let nextChunk = atomicModifyIORef' chunksRef (\cs -> case cs of [] -> ([], BS.empty); (c : rest) -> (rest, c))
      req =
        Wai.setRequestBodyChunks
          nextChunk
          defaultRequest
            { Wai.requestMethod = meth,
              Wai.pathInfo = path,
              Wai.requestHeaders = hdrs,
              Wai.requestHeaderHost = lookup "Host" hdrs,
              Wai.requestBodyLength = KnownLength (fromIntegral (BS.length body))
            }
  out <- newIORef Nothing
  ResponseReceived <- app req $ \resp -> do
    r <- readWaiResponse resp
    writeIORef out (Just r)
    pure ResponseReceived
  maybe (assertFailure "application did not respond") pure =<< readIORef out

runAppChunked :: Wai.Application -> Method -> [Text] -> [Header] -> [ByteString] -> IO RawResp
runAppChunked app meth path hdrs chunks = do
  chunksRef <- newIORef chunks
  let nextChunk = atomicModifyIORef' chunksRef (\cs -> case cs of [] -> ([], BS.empty); (c : rest) -> (rest, c))
      req =
        Wai.setRequestBodyChunks
          nextChunk
          defaultRequest
            { Wai.requestMethod = meth,
              Wai.pathInfo = path,
              Wai.requestHeaders = hdrs,
              Wai.requestHeaderHost = lookup "Host" hdrs,
              Wai.requestBodyLength = ChunkedBody
            }
  out <- newIORef Nothing
  ResponseReceived <- app req $ \resp -> do
    r <- readWaiResponse resp
    writeIORef out (Just r)
    pure ResponseReceived
  maybe (assertFailure "application did not respond") pure =<< readIORef out

readWaiResponse :: Wai.Response -> IO RawResp
readWaiResponse (ResponseBuilder st hdrs b) = pure (RawResp (statusCode st) hdrs (toLazyByteString b))
readWaiResponse _ = assertFailure "expected ResponseBuilder"

stdHeaders :: [Header]
stdHeaders =
  [ ("Host", "127.0.0.1:7421"),
    ("Content-Type", "application/json"),
    ("Accept", "application/json, text/event-stream")
  ]

rpc :: Int -> Text -> Value -> ByteString
rpc i m p = BL.toStrict (A.encode (object ["jsonrpc" .= ("2.0" :: Text), "id" .= i, "method" .= m, "params" .= p]))

initReq :: Text -> Text -> ByteString
initReq ver clientName =
  rpc 1 "initialize" (object ["protocolVersion" .= ver, "clientInfo" .= object ["name" .= clientName]])

decodeBody :: RawResp -> IO Value
decodeBody r = case A.eitherDecode (rrBody r) of
  Right v -> pure v
  Left e -> assertFailure ("expected JSON body, got error: " <> e <> " in " <> show (rrBody r))

dummyApp :: McpConfig -> Wai.Application
dummyApp cfg = application 7421 (routesFor cfg) (\_ (_ :: ToolCall IdSpec) -> pure (ToolResult "ok" False Nothing))

-- Session ID tests ------------------------------------------------------

sessionCases :: TestTree
sessionCases =
  testGroup
    "self-contained session IDs"
    [ testCase "round-trips agent and protocol version" $ do
        let sid = encodeSessionId "claude-code" "2025-11-25" "\x01\x02\xab\xcd"
        decodeSessionId sid @?= Just (Session "claude-code" "2025-11-25"),
      testCase "round-trips empty agent" $ do
        let sid = encodeSessionId "" "2025-03-26" "\xde\xad\xbe\xef"
        decodeSessionId sid @?= Just (Session "" "2025-03-26"),
      testCase "rejects unsupported protocol version" $
        decodeSessionId (encodeSessionId "claude-code" "2024-11-05" "\x01\x02") @?= Nothing,
      testCase "rejects malformed tokens and invalid agent names" $ do
        decodeSessionId "not-a-session" @?= Nothing
        decodeSessionId "zz.2025-11-25.0102" @?= Nothing
        decodeSessionId (encodeSessionId "bad\nagent" "2025-11-25" "\x01\x02") @?= Nothing
    ]

-- Header and security tests ---------------------------------------------

headerCases :: TestTree
headerCases =
  testGroup
    "headers and security"
    [ testCase "rejects wrong or missing Host with 403" $ do
        let app = dummyApp defaultMcpConfig
        r1 <- runApp app "POST" ["mcp"] [("Content-Type", "application/json")] (rpc 1 "ping" (object []))
        rrStatus r1 @?= 403
        r2 <- runApp app "POST" ["mcp"] [("Host", "evil.example:7421"), ("Content-Type", "application/json")] (rpc 1 "ping" (object []))
        rrStatus r2 @?= 403,
      testCase "rejects any Origin header with 403" $ do
        let app = dummyApp defaultMcpConfig
        r <- runApp app "POST" ["mcp"] (("Origin", "http://127.0.0.1:7421") : stdHeaders) (rpc 1 "ping" (object []))
        rrStatus r @?= 403,
      testCase "unknown paths including OAuth probes return 404" $ do
        let app = dummyApp defaultMcpConfig
        r <- runApp app "GET" [".well-known", "oauth-authorization-server"] [("Host", "127.0.0.1:7421")] BS.empty
        rrStatus r @?= 404,
      testCase "GET /mcp returns 405 with Allow header" $ do
        let app = dummyApp defaultMcpConfig
        r <- runApp app "GET" ["mcp"] [("Host", "127.0.0.1:7421")] BS.empty
        rrStatus r @?= 405
        lookup "Allow" (rrHeaders r) @?= Just "POST, DELETE",
      testCase "DELETE /mcp returns 204" $ do
        let app = dummyApp defaultMcpConfig
        r <- runApp app "DELETE" ["mcp"] [("Host", "127.0.0.1:7421")] BS.empty
        rrStatus r @?= 204
        rrBody r @?= BL.empty,
      testCase "POST without application/json Content-Type returns 415" $ do
        let app = dummyApp defaultMcpConfig
        r <- runApp app "POST" ["mcp"] [("Host", "127.0.0.1:7421"), ("Content-Type", "text/plain")] (rpc 1 "ping" (object []))
        rrStatus r @?= 415,
      testCase "Accept header is lenient when absent or wildcard and 406 when incompatible" $ do
        let app = dummyApp defaultMcpConfig
        r1 <- runApp app "POST" ["mcp"] [("Host", "127.0.0.1:7421"), ("Content-Type", "application/json; charset=utf-8")] (rpc 1 "ping" (object []))
        rrStatus r1 @?= 200
        r2 <- runApp app "POST" ["mcp"] [("Host", "127.0.0.1:7421"), ("Content-Type", "application/json"), ("Accept", "text/html")] (rpc 1 "ping" (object []))
        rrStatus r2 @?= 406,
      testCase "MCP-Protocol-Version rejects unsupported version with 400" $ do
        let app = dummyApp defaultMcpConfig
        r1 <- runApp app "POST" ["mcp"] (("MCP-Protocol-Version", "2024-11-05") : stdHeaders) (rpc 1 "ping" (object []))
        rrStatus r1 @?= 400
        r2 <- runApp app "POST" ["mcp"] (("MCP-Protocol-Version", "2025-11-25") : stdHeaders) (rpc 1 "ping" (object []))
        rrStatus r2 @?= 200,
      testCase "rejects oversized chunked request body with 413" $ do
        let app = dummyApp defaultMcpConfig
            bigChunk = BS.replicate (1024 * 1024) 65
            chunks = replicate (maxRequestLine `div` (1024 * 1024) + 1) bigChunk
        r <- runAppChunked app "POST" ["mcp"] stdHeaders chunks
        rrStatus r @?= 413
    ]

-- Protocol and routing tests --------------------------------------------

protocolCases :: TestTree
protocolCases =
  testGroup
    "protocol and routing"
    [ testCase "initialize excludes 2024-11-05, adds cwd instruction, and mints Mcp-Session-Id" $ do
        let app = dummyApp defaultMcpConfig {mcpAgent = ""}
        r <- runApp app "POST" ["mcp"] stdHeaders (initReq "2024-11-05" "Claude Code")
        rrStatus r @?= 200
        v <- decodeBody r
        at ["result", "protocolVersion"] v @?= Just (String "2025-11-25")
        case at ["result", "instructions"] v of
          Just (String inst) -> assertBool "mentions cwd" ("Pass cwd" `T.isInfixOf` inst)
          other -> assertFailure ("expected instructions, got " <> show other)
        case lookup "Mcp-Session-Id" (rrHeaders r) of
          Nothing -> assertFailure "missing Mcp-Session-Id"
          Just rawSid -> decodeSessionId (decodeUtf8 rawSid) @?= Just (Session "claude-code" "2025-11-25"),
      testCase "notifications return 202 with empty body" $ do
        let app = dummyApp defaultMcpConfig
            notif = BL.toStrict (A.encode (object ["jsonrpc" .= ("2.0" :: Text), "method" .= ("notifications/initialized" :: Text)]))
        r <- runApp app "POST" ["mcp"] stdHeaders notif
        rrStatus r @?= 202
        rrBody r @?= BL.empty,
      testCase "malformed JSON and JSON arrays return 400 with JSON-RPC error" $ do
        let app = dummyApp defaultMcpConfig
        r1 <- runApp app "POST" ["mcp"] stdHeaders "{bad"
        rrStatus r1 @?= 400
        v1 <- decodeBody r1
        at ["error", "code"] v1 @?= Just (Number (-32700))
        r2 <- runApp app "POST" ["mcp"] stdHeaders "[{}]"
        rrStatus r2 @?= 400
        v2 <- decodeBody r2
        at ["error", "code"] v2 @?= Just (Number (-32600)),
      testCase "invalid Mcp-Session-Id is 400 on non-initialize and ignored on initialize" $ do
        let app = dummyApp defaultMcpConfig
            badHdrs = ("Mcp-Session-Id", "bogus") : stdHeaders
        r1 <- runApp app "POST" ["mcp"] badHdrs (rpc 1 "ping" (object []))
        rrStatus r1 @?= 400
        r2 <- runApp app "POST" ["mcp"] badHdrs (initReq "2025-11-25" "codex")
        rrStatus r2 @?= 200
        assertBool "minted fresh session" (isJust (lookup "Mcp-Session-Id" (rrHeaders r2))),
      testCase "multiple clients keep distinct clientInfo.name agents via Mcp-Session-Id" $ do
        seenRef <- newIORef ([] :: [Text])
        let app = application 7421 (routesFor defaultMcpConfig {mcpAgent = ""}) $ \cfg (_ :: ToolCall IdSpec) -> do
              atomicModifyIORef' seenRef (\xs -> (mcpAgent cfg : xs, ()))
              pure (ToolResult (mcpAgent cfg) False Nothing)
        ra <- runApp app "POST" ["mcp"] stdHeaders (initReq "2025-11-25" "Claude Code")
        rb <- runApp app "POST" ["mcp"] stdHeaders (initReq "2025-11-25" "Codex")
        let sidA = fromMaybe "" (lookup "Mcp-Session-Id" (rrHeaders ra))
            sidB = fromMaybe "" (lookup "Mcp-Session-Id" (rrHeaders rb))
            callPing = rpc 2 "tools/call" (object ["name" .= ("context" :: Text), "arguments" .= object []])
        cA <- runApp app "POST" ["mcp"] (("Mcp-Session-Id", sidA) : stdHeaders) callPing
        cB <- runApp app "POST" ["mcp"] (("Mcp-Session-Id", sidB) : stdHeaders) callPing
        rrStatus cA @?= 200
        rrStatus cB @?= 200
        seen <- readIORef seenRef
        seen @?= ["codex", "claude-code"],
      testCase "path routing exposes ordinary, topic, and maintenance tool sets" $ do
        let app = dummyApp defaultMcpConfig
            listTools p = do
              r <- runApp app "POST" p stdHeaders (rpc 1 "tools/list" (object []))
              rrStatus r @?= 200
              v <- decodeBody r
              case at ["result", "tools"] v of
                Just (Array arr) -> pure [n | Object o <- foldr (:) [] arr, Just (String n) <- [KM.lookup "name" o]]
                other -> assertFailure ("expected tools array, got " <> show other)
        tTopic <- listTools ["mcp", "topic"]
        tMaint <- listTools ["mcp", "maintenance"]
        assertBool "topic has recall" ("recall" `elem` tTopic)
        assertBool "maintenance has ref_list" ("ref_list" `elem` tMaint)
        assertBool "replicated routes map" (length (routesFor defaultMcpConfig {mcpToolSet = Replicated}) == 2)
    ]

-- Store and concurrency tests -------------------------------------------

storeCases :: TestTree
storeCases =
  testGroup
    "store integration and concurrency"
    [ testCase "HOME is preserved for ~ tier rules when default cwd is Nothing, and relative cwd is rejected" $
        withOpsEnv $ \_ env -> do
          let baseCfg = defaultMcpConfig {mcpHome = "/h", mcpTransport = Http, mcpAgent = ""}
          let app = application 7421 (routesFor baseCfg) (\now -> runTool now env)
              call name args = do
                r <- runApp app "POST" ["mcp"] stdHeaders (rpc 1 "tools/call" (object ["name" .= (name :: Text), "arguments" .= args]))
                rrStatus r @?= 200
                decodeBody r
          _ <- call "add" (object ["ref" .= ("me/profile" :: Text), "kind" .= ("fact" :: Text), "body" .= ("profile body" :: Text)])
          _ <- call "add" (object ["ref" .= ("me/proj" :: Text), "kind" .= ("fact" :: Text), "body" .= ("project body" :: Text)])
          _ <- call "add" (object ["ref" .= ("policy/tiers" :: Text), "kind" .= ("fact" :: Text), "body" .= ("always: me/profile\nat ~/devel/p: me/proj\nlog ~/devel/p: me/log/p" :: Text)])
          -- With ~-matching absolute cwd
          v1 <- call "context" (object ["cwd" .= ("/h/devel/p/src" :: Text)])
          at ["result", "isError"] v1 @?= Just (Bool False)
          case at ["result", "content"] v1 of
            Just (Array arr) -> case foldr (:) [] arr of
              (Object o : _) | Just (String t) <- KM.lookup "text" o -> do
                assertBool "has profile" ("profile body" `T.isInfixOf` t)
                assertBool "has project via ~ rule" ("project body" `T.isInfixOf` t)
              _ -> assertFailure "unexpected content"
            _ -> assertFailure "unexpected result"
          -- Without cwd: includes hint
          v2 <- call "context" (object [])
          case at ["result", "content"] v2 of
            Just (Array arr) -> case foldr (:) [] arr of
              (Object o : _)
                | Just (String t) <- KM.lookup "text" o ->
                    assertBool "mentions missing cwd" ("No cwd was given" `T.isInfixOf` t)
              _ -> assertFailure "unexpected content"
            _ -> assertFailure "unexpected result"
          -- Relative cwd is rejected
          v3 <- call "context" (object ["cwd" .= ("devel/p" :: Text)])
          at ["result", "isError"] v3 @?= Just (Bool True)
          -- Note without cwd fails schema/arg check, with absolute cwd succeeds
          v4 <- call "note" (object ["body" .= ("hello" :: Text), "cwd" .= ("/h/devel/p" :: Text)])
          at ["result", "isError"] v4 @?= Just (Bool False)
    ]

-- Pool tests ------------------------------------------------------------

poolCases :: TestTree
poolCases =
  testGroup
    "connection pool"
    [ testCase "a held check holds up neither the reads nor the writes" $
        withPooledApp 4 id $ \pool app -> do
          callOk app "add" (addArgs "me/one" "alpha")
          second <- withSlot pool Checking $ \_ -> do
            rs <- together [if even n then search app "alpha" else refList app | n <- [1 .. 16 :: Int]]
            rs @?= replicate 16 ok
            soon (callTool app "add" (addArgs "me/two" "beta")) >>= (@?= ok)
            -- Another check has to wait.
            second <- async (callTool app "check" (object []))
            second <$ stillBusy second
          result second >>= (@?= ok),
      testCase "as many reads run at once as there are readers, and no more" $
        withPooledApp 3 id $ \pool app -> do
          -- Each one waits inside its slot for the others, so this ends only if
          -- the three are in at the same time.
          inside <- newMVar (0 :: Int)
          full <- newEmptyMVar
          release <- newEmptyMVar
          held <- forM [1 .. 3 :: Int] $ \_ -> async . withSlot pool Reading $ \_ -> do
            n <- modifyMVar inside (\n -> pure (n + 1, n + 1))
            when (n == 3) (putMVar full ())
            readMVar release
          soon (takeMVar full)
          fourth <- async (refList app)
          stillBusy fourth
          -- A write has its own lane.
          soon (callTool app "add" (addArgs "me/one" "alpha")) >>= (@?= ok)
          putMVar release ()
          mapM_ result held
          result fourth >>= (@?= ok),
      testCase "many writes at once all succeed, one after the other" $
        withPooledApp 4 id $ \pool app -> do
          callOk app "add" (addArgs "me/list" "start")
          running <- newIORef (0 :: Int)
          most <- newIORef (0 :: Int)
          -- The lock of the store gives up after one second. The lane has no limit.
          rs <- together ([callTool' "topic" app "add_to" (object ["topic" .= ("me/list" :: Text), "text" .= ("line " <> tshow n)]) | n <- [1 .. 40 :: Int]] <> [ok <$ slotted running most pool | _ <- [1 .. 10 :: Int]])
          rs @?= replicate 50 ok
          readIORef most >>= (@?= 1)
          t <- textOf =<< callRaw ["maintenance"] app "get" (object ["ref" .= ("me/list" :: Text)])
          [n | n <- [1 .. 40 :: Int], ("line " <> tshow n) `notElem` T.lines t] @?= [],
      testCase "a new memory is in every search that starts after its add" $
        withPooledApp 4 id $ \_ app -> do
          -- A sync with an old list of the store must not delete the row that
          -- another sync just added.
          rs <- together [mapM (addThenFind app w) [1 .. 12 :: Int] | w <- [1 .. 8 :: Int]]
          concat rs @?= replicate 96 True,
      testCase "searches that wait for the embedding command hold no reader" $
        withSystemTempDirectory "akyuu-embed" $ \marks -> do
          let release = marks </> "release"
              -- Stores vectors at once, and holds the vector of a query.
              command = "[ \"$AKYUU_EMBED_ROLE\" = document ] || { mktemp " <> marks <> "/started.XXXXXX >/dev/null; while ! [ -e " <> release <> " ]; do sleep 0.02; done; }; echo '[1,0]'"
              waitStarted n = do
                names <- listDirectory marks
                if length (filter ("started" `isPrefixOf`) names) >= n then pure () else threadDelay 10000 >> waitStarted n
          path <- getEnv "PATH"
          cfg <- right =<< loadConfigWithEnv Nothing [("AKYUU_CONFIG", "/dev/null"), ("PATH", path), ("AKYUU_EMBED_COMMAND", command), ("AKYUU_EMBED_MODEL", "held")]
          withPooledApp 2 (\e -> e {envConfig = cfg}) $ \pool app -> do
            callOk app "add" (addArgs "me/one" "one")
            -- More of them than there are readers.
            found <- forM [1 .. 5 :: Int] $ \_ -> async (search app "one")
            soon (waitStarted 5)
            soon (refList app) >>= (@?= ok)
            soon (callTool app "add" (addArgs "me/two" "two")) >>= (@?= ok)
            mapM_ stillBusy found
            writeFile release ""
            mapM result found >>= (@?= replicate 5 ok)
            -- Every slot came back, once.
            soon (drain 5000000 pool) >>= (@?= True),
      testCase "a call that fails outside its slot does not give the slot back twice" $
        withPooledApp 1 id $ \pool app -> do
          r <- try (withSlot pool Reading (\env -> envOutside env (ioError (userError "no model"))))
          either (\e -> ioeGetErrorString e) (\() -> "no error") r @?= "no model"
          -- One reader: a lost slot would block this, and a second copy would
          -- let the next two in together.
          soon (refList app) >>= (@?= ok)
          withSlot pool Reading (\_ -> async (refList app) >>= \r2 -> stillBusy r2 >> pure r2) >>= result >>= (@?= ok),
      testCase "drain waits for the calls of every lane, and closes the connections" $
        withPooledApp 2 id $ \pool _ -> do
          release <- newEmptyMVar
          entered <- forM [minBound .. maxBound] $ \lane -> do
            here <- newEmptyMVar
            done <- async . withSlot pool lane $ \env -> do
              putMVar here ()
              readMVar release
              -- The connection must still be open here.
              either (const False) (const True) <$> cachedIds (envCache env)
            soon (takeMVar here)
            pure done
          drained <- async (drain 10000000 pool)
          stillBusy drained
          putMVar release ()
          mapM result entered >>= (@?= [True, True, True])
          result drained >>= (@?= True)
          -- Nobody gets a connection after that.
          late <- async (withSlot pool Reading (\_ -> pure ()))
          stillBusy late,
      testCase "drain leaves the connection of a call that is too slow open" $
        withPooledApp 2 id $ \pool _ -> do
          release <- newEmptyMVar
          here <- newEmptyMVar
          slow <- async . withSlot pool Checking $ \env -> do
            putMVar here ()
            takeMVar release
            -- Both the connection of the slot and the one of the sync.
            a <- cachedIds (envCache env)
            b <- Cache.sync (envCache env) (envStore env)
            pure (either (const False) (const True) a, either (const False) (const True) b)
          soon (takeMVar here)
          soon (drain 100000 pool) >>= (@?= False)
          putMVar release ()
          result slow >>= (@?= (True, True)),
      testCase "drain waits for a call inside envOutside instead of treating it as idle" $
        withPooledApp 2 id $ \pool _ -> do
          here <- newEmptyMVar
          release <- newEmptyMVar
          call <- async . withSlot pool Reading $ \env -> do
            envOutside env $ do
              putMVar here ()
              takeMVar release
            either (const False) (const True) <$> cachedIds (envCache env)
          soon (takeMVar here)
          drained <- async (drain 10000000 pool)
          stillBusy drained
          putMVar release ()
          result call >>= (@?= True)
          result drained >>= (@?= True),
      testCase "nested envOutside does not duplicate a slot" $
        withPooledApp 1 id $ \pool app -> do
          withSlot pool Reading $ \env ->
            envOutside env (envOutside env (pure ()))
          soon (refList app) >>= (@?= ok)
          withSlot pool Reading (\_ -> async (refList app) >>= \r2 -> stillBusy r2 >> pure r2) >>= result >>= (@?= ok)
    ]
  where
    ok = Just (Bool False)
    tshow = T.pack . show

    -- An app on a pool of this many readers, on a new store.
    withPooledApp :: Int -> (Env -> Env) -> (Pool -> Wai.Application -> IO a) -> IO a
    withPooledApp n change act = withOpsEnv $ \_ env ->
      right =<< withPool n (change env) (\pool -> act pool (application 7421 (routesFor defaultMcpConfig {mcpHome = "/h", mcpTransport = Http, mcpAgent = "tester"}) (runPooled pool)))

    callRaw set app name args = do
      r <- runApp app "POST" ("mcp" : set) stdHeaders (rpc 1 "tools/call" (object ["name" .= (name :: Text), "arguments" .= args]))
      rrStatus r @?= 200
      decodeBody r
    callTool' set app name args = at ["result", "isError"] <$> callRaw [set] app name args
    callTool = callTool' "maintenance"
    callOk app name args = callTool app name args >>= (@?= ok)
    addArgs :: Text -> Text -> Value
    addArgs ref body = object ["ref" .= ref, "kind" .= ("fact" :: Text), "agent" .= ("tester" :: Text), "body" .= body]
    search app q = callTool app "search" (object ["query" .= (q :: Text)])
    refList app = callTool app "ref_list" (object [])
    textOf v = case at ["result", "content"] v of
      Just (Array arr) | (Object o : _) <- foldr (:) [] arr, Just (String t) <- KM.lookup "text" o -> pure t
      other -> assertFailure ("expected text content, got " <> show other)

    addThenFind app w n = do
      let word = "w" <> tshow w <> "x" <> tshow n
      callOk app "add" (addArgs ("me/" <> word) ("holds " <> word))
      t <- textOf =<< callRaw ["maintenance"] app "search" (object ["query" .= word, "mode" .= ("text" :: Text)])
      pure (("me/" <> word) `T.isInfixOf` t)

    slotted running most pool = withSlot pool Writing $ \_ -> do
      n <- atomicModifyIORef' running (\x -> (x + 1, x + 1))
      atomicModifyIORef' most (\m -> (max m n, ()))
      threadDelay 1000
      atomicModifyIORef' running (\x -> (x - 1, ()))

-- Run an action in its own thread. 'result' gives what it returned or threw.
async :: IO a -> IO (MVar (Either SomeException a))
async act = do
  mv <- newEmptyMVar
  mv <$ forkIO (try act >>= putMVar mv)

result :: MVar (Either SomeException a) -> IO a
result mv = soon (takeMVar mv) >>= either throwIO pure

together :: [IO a] -> IO [a]
together acts = mapM async acts >>= mapM result

-- An action that must end. The limit is only for a test that hangs.
soon :: IO a -> IO a
soon act = maybe (assertFailure "still waiting after 20 seconds") pure =<< timeout 20000000 act

-- The thread has no result yet, also after some time to get one.
stillBusy :: MVar (Either SomeException a) -> IO ()
stillBusy mv = threadDelay 100000 >> isEmptyMVar mv >>= assertBool "the call did not wait"
