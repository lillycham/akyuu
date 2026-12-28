{-# LANGUAGE OverloadedStrings #-}

module MCPHttpTests (mcpHttpTests) where

import Akyuu.Cache (forget)
import Akyuu.Config (loadConfigWithEnv)
import Akyuu.Id (render)
import Akyuu.MCP (McpConfig (mcpAgent, mcpHome, mcpToolSet, mcpTransport), ToolCall, ToolResult (ToolResult), ToolSet (Replicated), Transport (Http), defaultMcpConfig, maxRequestLine, runTool)
import Akyuu.MCP.Http (Session (Session), application, decodeSessionId, encodeSessionId, routesFor, serialised)
import Akyuu.Memory (memoryId, renderMemory)
import Akyuu.Ops (Env (envCache, envConfig, envStore), IdSpec, addUnderRef, releasing, searchMemories, supersedeMemory, withEnv)
import Akyuu.Query (SearchResult (matches), defaultSearchOptions)
import Akyuu.Refs (mkName)
import Akyuu.Store qualified as Store
import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, takeMVar, tryReadMVar)
import Control.Exception (SomeException, throwIO, try)
import Control.Monad (forM, forM_)
import Data.Aeson (Value (Array, Bool, Number, Object, String), object, (.=))
import Data.Aeson qualified as A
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
import OpsTests (note, withOpsEnv)
import Support (at, mem, must, right)
import System.Directory (doesFileExist)
import System.Environment (getEnv)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString)
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))
import Test.Tasty.QuickCheck (Gen, choose, elements, forAll, frequency, ioProperty, testProperty, (===))

mcpHttpTests :: TestTree
mcpHttpTests =
  testGroup
    "Akyuu.MCP.Http"
    [ sessionCases,
      headerCases,
      protocolCases,
      bodyCases,
      storeCases,
      externalCases
    ]

-- Helpers ---------------------------------------------------------------

data RawResp = RawResp
  { rrStatus :: Int,
    rrHeaders :: [Header],
    rrBody :: BL.ByteString
  }

runApp :: Wai.Application -> Method -> [Text] -> [Header] -> ByteString -> IO RawResp
runApp app meth path hdrs body =
  runAppWith app meth path hdrs (KnownLength (fromIntegral (BS.length body))) =<< piecesOf [body | not (BS.null body)]

runAppChunked :: Wai.Application -> Method -> [Text] -> [Header] -> [ByteString] -> IO RawResp
runAppChunked app meth path hdrs chunks = runAppWith app meth path hdrs ChunkedBody =<< piecesOf chunks

-- | An action that gives the next piece at each call, and then empty ones.
piecesOf :: [ByteString] -> IO (IO ByteString)
piecesOf chunks = do
  chunksRef <- newIORef chunks
  pure (atomicModifyIORef' chunksRef (\cs -> case cs of [] -> ([], BS.empty); (c : rest) -> (rest, c)))

runAppWith :: Wai.Application -> Method -> [Text] -> [Header] -> RequestBodyLength -> IO ByteString -> IO RawResp
runAppWith app meth path hdrs len nextChunk = do
  let req =
        Wai.setRequestBodyChunks
          nextChunk
          defaultRequest
            { Wai.requestMethod = meth,
              Wai.pathInfo = path,
              Wai.requestHeaders = hdrs,
              Wai.requestHeaderHost = lookup "Host" hdrs,
              Wai.requestBodyLength = len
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

-- Request body tests ----------------------------------------------------

-- | Cut a body in pieces. No piece is empty: an empty one ends the body.
genPieces :: ByteString -> Gen [ByteString]
genPieces body
  | BS.null body = pure []
  | otherwise = do
      n <- frequency [(3, choose (1, 4)), (1, choose (1, BS.length body))]
      let (piece, rest) = BS.splitAt n body
      (piece :) <$> genPieces rest

bodyCases :: TestTree
bodyCases =
  testGroup
    "request bodies"
    [ testCase "the answer that the next test compares holds the text of the call" $ do
        t <- rrBody <$> runApp echoApp "POST" ["mcp"] stdHeaders addCall
        assertBool (show t) ("\\33590 \\127861 \\233" `T.isInfixOf` T.replace "\\\\" "\\" (decodeUtf8 (BL.toStrict t))),
      testProperty "a body gives the same answer in any pieces, also cut inside a character" $
        forAll (elements bodies) $ \body ->
          forAll (genPieces body) $ \pieces -> ioProperty $ do
            whole <- runApp echoApp "POST" ["mcp"] stdHeaders body
            cut <- runAppChunked echoApp "POST" ["mcp"] stdHeaders pieces
            pure ((rrStatus cut, rrBody cut) === (rrStatus whole, rrBody whole)),
      testProperty "a body that ends too soon is a parse error, and no tool runs" $
        forAll (choose (0, BS.length addCall - 1)) $ \n -> ioProperty $ do
          (calls, app) <- countingApp
          r <- runAppChunked app "POST" ["mcp"] stdHeaders [BS.take n addCall | n > 0]
          code <- at ["error", "code"] <$> decodeBody r
          ran <- readIORef calls
          pure ((rrStatus r, code, ran) === (400, Just (Number (-32700)), 0)),
      testCase "a body that is not UTF-8, or that has more after the JSON, is a parse error" $ do
        (calls, app) <- countingApp
        forM_ [BS.map (\c -> if c == 0x7e then 0xff else c) addCall, addCall <> addCall, addCall <> "x", "\0", "\xef\xbb\xbf"] $ \body -> do
          r <- runAppChunked app "POST" ["mcp"] stdHeaders [body]
          code <- at ["error", "code"] <$> decodeBody r
          (rrStatus r, code) @?= (400, Just (Number (-32700)))
        readIORef calls >>= (@?= 0),
      testCase "a chunked body of exactly the limit runs, and one byte more is a 413" $ do
        (calls, app) <- countingApp
        let padded = addCall <> BS.replicate (maxRequestLine - BS.length addCall) 0x20
        r1 <- runAppChunked app "POST" ["mcp"] stdHeaders (blocks padded)
        rrStatus r1 @?= 200
        readIORef calls >>= (@?= 1)
        r2 <- runAppChunked app "POST" ["mcp"] stdHeaders (blocks padded <> [" "])
        rrStatus r2 @?= 413
        readIORef calls >>= (@?= 1),
      testCase "a chunked body that never ends is refused at the limit" $ do
        (calls, app) <- countingApp
        given <- newIORef (0 :: Int)
        let block = BS.replicate (1024 * 1024) 0x20
            next = atomicModifyIORef' given (\n -> (n + 1, block))
        r <- timeout 20000000 (runAppWith app "POST" ["mcp"] stdHeaders ChunkedBody next)
        fmap rrStatus r @?= Just 413
        readIORef given >>= (@?= maxRequestLine `div` BS.length block + 1)
        readIORef calls >>= (@?= 0),
      testCase "a client that goes away in the middle of a body runs no tool, and the next call works" $ do
        (calls, app) <- countingApp
        sent <- newIORef False
        let next = do
              before <- atomicModifyIORef' sent (True,)
              if before then ioError (userError "the client went away") else pure (BS.take 20 addCall)
        r <- try (runAppWith app "POST" ["mcp"] stdHeaders ChunkedBody next)
        either (\e -> ioeGetErrorString e @?= "the client went away") (const (assertFailure "expected the error of the connection")) r
        readIORef calls >>= (@?= 0)
        after <- runApp app "POST" ["mcp"] stdHeaders addCall
        rrStatus after @?= 200
        readIORef calls >>= (@?= 1)
    ]
  where
    addCall = rpc 7 "tools/call" (object ["name" .= ("add" :: Text), "arguments" .= object ["ref" .= ("me/tea" :: Text), "kind" .= ("fact" :: Text), "body" .= ("tea ~ \33590 \127861 \233" :: Text)]])
    bodies = [addCall, BS.take 60 addCall, rpc 1 "ping" (object []), initReq "2025-11-25" "\33590", "[{}]", "{\"a\": \xe8\x8c}", ""]
    -- The answer holds the call, so a character that a cut broke would show.
    -- 'initialize' makes a random session id, but only in a header.
    echoApp = application 7421 (routesFor defaultMcpConfig) (\_ (c :: ToolCall IdSpec) -> pure (ToolResult (T.pack (show c)) False Nothing))
    countingApp = do
      calls <- newIORef (0 :: Int)
      pure (calls, application 7421 (routesFor defaultMcpConfig) (\_ (_ :: ToolCall IdSpec) -> ToolResult "ok" False Nothing <$ atomicModifyIORef' calls (\n -> (n + 1, ()))))
    blocks b
      | BS.null b = []
      | otherwise = let (x, rest) = BS.splitAt (1024 * 1024) b in x : blocks rest

-- Store and concurrency tests -------------------------------------------

storeCases :: TestTree
storeCases =
  testGroup
    "store integration and concurrency"
    [ testCase "HOME is preserved for ~ tier rules when default cwd is Nothing, and relative cwd is rejected" $
        withOpsEnv $ \_ env -> do
          let baseCfg = defaultMcpConfig {mcpHome = "/h", mcpTransport = Http, mcpAgent = ""}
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
          let baseCfg = defaultMcpConfig {mcpHome = "/h", mcpTransport = Http}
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
              baseCfg = defaultMcpConfig {mcpHome = "/h", mcpTransport = Http}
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

-- Writes from outside of the server --------------------------------------

-- | The server shares its store with the CLI and with other servers. These tests
-- write next to it, and then ask it at once: no write may need a wait.
externalCases :: TestTree
externalCases =
  testGroup
    "writes from outside of the server"
    [ testCase "a search sees each outside change to the store at once" $
        withServer $ \dir call -> withOther dir $ \other -> do
          let topic = must (mkName "me/topic")
              finds w = found call w
          finds "alpha" >>= (@?= False)
          -- The other process has its own connection to the same cache.
          v1 <- right =<< addUnderRef other topic (note "alpha words" [])
          finds "alpha" >>= (@?= True)
          v2 <- right =<< supersedeMemory other topic Nothing (note "beta words" [])
          getRef call "me/topic" >>= assertBool "the ref gives the new text" . T.isInfixOf "beta words"
          old <- searchText call "alpha"
          assertBool (T.unpack old) (("superseded by " <> T.take 19 (render v2)) `T.isInfixOf` old)
          -- The rows go through the other cache, and then the object itself.
          right =<< forget (envCache other) v1
          finds "alpha" >>= (@?= True)
          right =<< Store.trash (envStore other) v1
          finds "alpha" >>= (@?= False)
          -- A file that is damaged, and then repaired in place.
          let m = mem "gamma words"
              path = Store.objectPath (envStore other) (memoryId m)
          _ <- right =<< Store.add (envStore other) m
          BS.writeFile path "half a memory"
          finds "gamma" >>= (@?= False)
          finds "beta" >>= (@?= True)
          BS.writeFile path (renderMemory m)
          finds "gamma" >>= (@?= True),
      testCase "each write is visible as soon as it returns, with many writers at once" $
        withServer $ \dir call -> do
          let rounds = [1 .. 5 :: Int]
              word who n = who <> T.pack (show n) <> "word"
              ref who n = "me/" <> word who n
              seen who n = do
                there <- found call (word who n)
                assertBool (T.unpack (word who n) <> " is not visible after its write") there
              viaOps who = withOther dir $ \other -> forM_ rounds $ \n -> do
                _ <- right =<< addUnderRef other (must (mkName (ref who n))) (note ("holds " <> word who n) [])
                seen who n
                getRef call (ref who n) >>= assertBool "get gives the text" . T.isInfixOf (word who n)
              viaStore who = do
                s <- right =<< Store.openStore dir
                forM_ rounds $ \n -> do
                  _ <- right =<< Store.add s (mem ("holds " <> word who n))
                  seen who n
              viaHttp who = withOther dir $ \other -> forM_ rounds $ \n -> do
                (failed, t) <- call "add" (object ["ref" .= ref who n, "kind" .= ("fact" :: Text), "agent" .= who, "body" .= ("holds " <> word who n)])
                assertBool (T.unpack t) (not failed)
                seen who n
                -- The other way: the outside sees the write of the server.
                r <- right =<< searchMemories other defaultSearchOptions (word who n)
                length (matches r) @?= 1
              writers = [("opsa", viaOps), ("opsb", viaOps), ("rawa", viaStore), ("rawb", viaStore), ("weba", viaHttp), ("webb", viaHttp)]
          dones <- forM writers $ \(who, act) -> do
            done <- newEmptyMVar
            done <$ forkIO (try (act who) >>= putMVar done)
          forM_ dones $ \done -> do
            r <- timeout 60000000 (takeMVar done)
            maybe (assertFailure "a writer did not end") (either (throwIO :: SomeException -> IO ()) pure) r
          -- Nothing was lost under the later writes.
          forM_ writers $ \(who, _) -> mapM_ (seen who) rounds
    ]
  where
    withServer act = withOpsEnv $ \dir env -> do
      lock <- newMVar ()
      let app = application 7421 (routesFor defaultMcpConfig {mcpHome = "/h", mcpTransport = Http, mcpAgent = "server"}) (serialised lock (\now -> runTool now (releasing lock env)))
      act dir $ \name args -> do
        r <- runApp app "POST" ["mcp", "maintenance"] stdHeaders (rpc 1 "tools/call" (object ["name" .= (name :: Text), "arguments" .= args]))
        rrStatus r @?= 200
        v <- decodeBody r
        case (at ["result", "isError"] v, at ["result", "content"] v) of
          (Just (Bool failed), Just (Array arr)) | (Object o : _) <- foldr (:) [] arr, Just (String t) <- KM.lookup "text" o -> pure (failed, t)
          _ -> assertFailure ("unexpected answer: " <> show v)
    -- Another process: its own environment, with its own connection.
    withOther :: FilePath -> (Env -> IO a) -> IO a
    withOther dir act = right =<< withEnv dir (fmap Right . act)
    searchText call w = do
      (failed, t) <- call "search" (object ["query" .= (w :: Text), "mode" .= ("text" :: Text), "hops" .= (0 :: Int)])
      assertBool (T.unpack t) (not failed)
      pure t
    -- The words are whole terms of the index, and near ones may match by the
    -- fuzzy step, so look for the word in the marks of a hit.
    found call w = T.isInfixOf ("[" <> w <> "]") <$> searchText call w
    getRef :: (Text -> Value -> IO (Bool, Text)) -> Text -> IO Text
    getRef call r = do
      (failed, t) <- call "get" (object ["ref" .= r])
      assertBool (T.unpack t) (not failed)
      pure t
