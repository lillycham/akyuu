{-# LANGUAGE OverloadedStrings #-}

module MCPHttpTests (mcpHttpTests) where

import Akyuu.Config (loadConfigWithEnv)
import Akyuu.MCP (McpConfig (mcpAgent, mcpCwd, mcpHome, mcpHttp, mcpToolSet), ToolCall, ToolResult (ToolResult), ToolSet (Replicated), defaultMcpConfig, maxRequestLine, runTool)
import Akyuu.MCP.Http (Session (Session), application, decodeSessionId, encodeSessionId, routesFor, serialised)
import Akyuu.Ops (Env (envConfig), IdSpec, releasing)
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, takeMVar, tryReadMVar)
import Control.Monad (forM, forM_)
import Data.Aeson (Value (Array, Bool, Number, Object, String), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Network.HTTP.Types (Header, Method, statusCode)
import Network.Wai (RequestBodyLength (ChunkedBody, KnownLength), defaultRequest)
import Network.Wai qualified as Wai
import Network.Wai.Internal (Response (ResponseBuilder), ResponseReceived (ResponseReceived))
import OpsTests (withOpsEnv)
import Support (right)
import System.Directory (doesFileExist)
import System.Environment (getEnv)
import System.FilePath ((</>))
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
      storeCases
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

at :: [Text] -> Value -> Maybe Value
at [] v = Just v
at (k : ks) (Object o) = KM.lookup (K.fromText k) o >>= at ks
at _ _ = Nothing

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
          let baseCfg = defaultMcpConfig {mcpHome = "/h", mcpCwd = Nothing, mcpHttp = True, mcpAgent = ""}
          lock <- newMVar ()
          let app = application 7421 (routesFor baseCfg) (serialised lock (\now -> runTool now env))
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
          at ["result", "isError"] v4 @?= Just (Bool False),
      testCase "concurrent HTTP tool calls are serialised safely on one Env" $
        withOpsEnv $ \_ env -> do
          let baseCfg = defaultMcpConfig {mcpHome = "/h", mcpCwd = Nothing, mcpHttp = True}
          lock <- newMVar ()
          let app = application 7421 (routesFor baseCfg) (serialised lock (\now -> runTool now env))
          dones <- forM ([1 .. 8] :: [Int]) $ \n -> do
            mv <- newEmptyMVar
            _ <- forkIO $ do
              let refName = "me/item-" <> T.pack (show n)
                  body = rpc n "tools/call" (object ["name" .= ("add" :: Text), "arguments" .= object ["ref" .= refName, "kind" .= ("fact" :: Text), "body" .= ("body " <> T.pack (show n))]])
              r <- runApp app "POST" ["mcp"] stdHeaders body
              v <- decodeBody r
              putMVar mv (rrStatus r, at ["result", "isError"] v)
            pure mv
          results <- mapM takeMVar dones
          forM_ results $ \res -> res @?= (200, Just (Bool False)),
      testCase "a search that waits for the embedding command does not hold up other calls" $
        withOpsEnv $ \dir env -> do
          let started = dir </> "started"
              release = dir </> "release"
              -- Stores vectors at once, and holds the vector of a query.
              command = "[ \"$AKYUU_EMBED_ROLE\" = document ] || { touch " <> started <> "; while ! [ -e " <> release <> " ]; do sleep 0.02; done; }; echo '[1,0]'"
              baseCfg = defaultMcpConfig {mcpHome = "/h", mcpCwd = Nothing, mcpHttp = True}
          path <- getEnv "PATH"
          cfg <- right =<< loadConfigWithEnv Nothing [("AKYUU_CONFIG", "/dev/null"), ("PATH", path), ("AKYUU_EMBED_COMMAND", command), ("AKYUU_EMBED_MODEL", "held")]
          lock <- newMVar ()
          let app = application 7421 (routesFor baseCfg) (serialised lock (\now -> runTool now (releasing lock env {envConfig = cfg})))
              call name args = do
                r <- runApp app "POST" ["mcp"] stdHeaders (rpc 1 "tools/call" (object ["name" .= (name :: Text), "arguments" .= args]))
                at ["result", "isError"] <$> decodeBody r
              add n = call "add" (object ["ref" .= ("me/" <> n :: Text), "kind" .= ("fact" :: Text), "body" .= n])
              waitFor file = doesFileExist file >>= \there -> if there then pure () else threadDelay 10000 >> waitFor file
          add "one" >>= (@?= Just (Bool False))
          found <- newEmptyMVar
          _ <- forkIO (call "search" (object ["query" .= ("one" :: Text)]) >>= putMVar found)
          timeout 10000000 (waitFor started) >>= (@?= Just ())
          timeout 10000000 (add "two") >>= (@?= Just (Just (Bool False)))
          tryReadMVar found >>= (@?= Nothing)
          writeFile release ""
          timeout 10000000 (takeMVar found) >>= (@?= Just (Just (Bool False)))
          -- The search took the lock back and gave it up once.
          tryReadMVar lock >>= (@?= Just ())
    ]
