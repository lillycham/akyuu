-- | Streamable HTTP transport for the Model Context Protocol (MCP).
--
-- Runs one long-lived local HTTP server on @127.0.0.1@ so N concurrent agent
-- threads can share a single @akyuu@ process, SQLite cache, and background
-- embedding worker.
--
-- = Threat model
--
-- Unlike "Akyuu.Web.Server", MCP endpoints can write to the store. Safety on a
-- single-user machine comes from:
--
-- * Binding exclusively to @127.0.0.1@ ('withLoopback' rejects anything else).
-- * Requiring the @Host@ header to match @127.0.0.1:PORT@ or @localhost:PORT@
--   ('hostAllowed'), blocking DNS rebinding.
-- * Rejecting any request that carries an @Origin@ header (@403@), and
--   requiring @Content-Type: application/json@ on @POST@ (@415@), blocking
--   cross-origin browser CSRF.
-- * Enforcing 'MCP.maxRequestLine' (16 MiB) on request bodies (@413@).
module Akyuu.MCP.Http
  ( defaultPort,
    defaultHttpEmbedCapacity,
    Runner,
    serialised,
    Session (..),
    encodeSessionId,
    decodeSessionId,
    mintSessionId,
    routesFor,
    application,
    serveHttp,
    serveHttpWithDrain,
    serve,
    serveReplica,
  )
where

import Akyuu.Cache (detachCache)
import Akyuu.MCP.Config (McpConfig (mcpAgent, mcpToolSet, mcpTransport), ToolSet (Maintenance, Ordinary, Replicated, Topic), Transport (Http))
import Akyuu.MCP.Protocol (McpTool, answerValue, httpSupportedVersions, logLine, maxRequestLine, parseErrorAnswer, sessionConfig)
import Akyuu.MCP.Replica (runReplicaTool)
import Akyuu.MCP.Run (runTool)
import Akyuu.MCP.Tool (ToolResult)
import Akyuu.NewMemory (checkField)
import Akyuu.Ops (Env (envCache), releasing)
import Akyuu.Sync.Topics qualified as Topics
import Akyuu.Web.Http (WebResponse (WebResponse), errorResponse, hostAllowed, hostRefused, jsonResponse, securityHeaders, toWai, withHeaders, withLoopback)
import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (MVar, newMVar, takeMVar, withMVar)
import Control.Exception (bracket)
import Control.Monad (void, when)
import Data.Aeson (Value (Number, Object, String))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as B16
import Data.ByteString.Char8 qualified as BC
import Data.Char (isHexDigit, toLower)
import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import Foreign.C.Types (CInt (CInt))
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Types (Status (statusCode), status200, status202, status204, status400, status403, status404, status405, status406, status413, status415)
import Network.Wai (Application, Request, RequestBodyLength (KnownLength), Response, getRequestBodyChunk, pathInfo, requestBodyLength, requestHeaderHost, requestHeaders, requestMethod)
import Network.Wai.Handler.Warp qualified as Warp
import System.IO (IOMode (ReadMode), withBinaryFile)
import System.Posix.Signals (Handler (Catch), installHandler, sigINT, sigTERM)
import System.Timeout (timeout)

foreign import ccall safe "akyuu_signal_watch_open"
  c_signalWatchOpen :: IO CInt

foreign import ccall safe "akyuu_signal_watch_wait"
  c_signalWatchWait :: CInt -> IO CInt

foreign import ccall safe "akyuu_signal_watch_close"
  c_signalWatchClose :: CInt -> IO ()

-- | Default port for @akyuu mcp --http@.
defaultPort :: Int
defaultPort = 7421

-- | Background embedding queue capacity for a shared HTTP daemon.
defaultHttpEmbedCapacity :: Int
defaultHttpEmbedCapacity = 128

-- | Tool execution seam. Standard v1 wraps 'runTool' with 'serialised'; a
-- future SQLite connection pool replaces only this runner.
type Runner c = McpConfig -> c -> IO ToolResult

-- | Serialise tool calls with a shared lock and log noticeable lock waits so
-- contention can be measured before introducing a connection pool. Logging
-- runs after releasing the lock so lock-wait logging itself cannot wedge the
-- store on a blocked stderr pipe.
serialised :: MVar () -> Runner c -> Runner c
serialised lock run cfg call = do
  t0 <- getMonotonicTimeNSec
  (waitMs, res) <- withMVar lock $ \_ -> do
    t1 <- getMonotonicTimeNSec
    r <- run cfg call
    pure ((t1 - t0) `div` 1000000, r)
  when (waitMs >= 100) $
    logLine ("akyuu mcp: waited " <> T.pack (show waitMs) <> "ms for store lock")
  pure res

-- | Self-contained session metadata decoded from @Mcp-Session-Id@.
data Session = Session
  { sessionAgent :: Text,
    sessionVersion :: Text
  }
  deriving (Eq, Show)

-- | Encode a self-contained @Mcp-Session-Id@:
-- @<hex(agent)>.<protocolVersion>.<hex(rand)>@.
encodeSessionId :: Text -> Text -> ByteString -> Text
encodeSessionId agent ver randBytes =
  let agentHex = decodeAscii (B16.encode (encodeUtf8 agent))
      randHex = decodeAscii (B16.encode randBytes)
   in agentHex <> "." <> ver <> "." <> randHex
  where
    decodeAscii = either (const "") id . decodeUtf8'

-- | Decode and validate a self-contained @Mcp-Session-Id@.
decodeSessionId :: Text -> Maybe Session
decodeSessionId raw = case T.splitOn "." raw of
  [agentHex, ver, randHex]
    | ver `elem` httpSupportedVersions,
      not (T.null randHex),
      T.all isHexDigit randHex,
      T.all isHexDigit agentHex -> do
        agentBytes <- either (const Nothing) Just (B16.decode (encodeUtf8 agentHex))
        agentText <- either (const Nothing) Just (decodeUtf8' agentBytes)
        validAgent <-
          if T.null agentText
            then Just ""
            else either (const Nothing) Just (checkField "agent" agentText)
        Just (Session validAgent ver)
  _ -> Nothing

-- | Mint a fresh @Mcp-Session-Id@ with 128 bits of randomness from
-- @/dev/urandom@.
mintSessionId :: Text -> Text -> IO Text
mintSessionId agent ver = do
  rand <- withBinaryFile "/dev/urandom" ReadMode (`BS.hGet` 16)
  pure (encodeSessionId agent ver rand)

-- | Build the HTTP route map for a base 'McpConfig'.
--
-- Standard stores expose the configured tool set at @/mcp@ plus explicit
-- @/mcp/ordinary@, @/mcp/topic@, and @/mcp/maintenance@ paths sharing one
-- store and lock. Replicated stores expose @/mcp@ and @/mcp/replicated@.
routesFor :: McpConfig -> Map [Text] McpConfig
routesFor base =
  let cfg = base {mcpTransport = Http}
   in case mcpToolSet cfg of
        Replicated ->
          Map.fromList
            [ (["mcp"], cfg),
              (["mcp", "replicated"], cfg)
            ]
        _ ->
          Map.fromList
            [ (["mcp"], cfg),
              (["mcp", "ordinary"], cfg {mcpToolSet = Ordinary}),
              (["mcp", "topic"], cfg {mcpToolSet = Topic}),
              (["mcp", "maintenance"], cfg {mcpToolSet = Maintenance})
            ]

-- | WAI application for Streamable HTTP MCP.
application :: forall c. (McpTool c) => Int -> Map [Text] McpConfig -> Runner c -> Application
application port routes run req respond
  | not (hostAllowed port (requestHeaderHost req)) =
      respond (toWai hostRefused)
  | isJust (lookup "Origin" hdrs) =
      respond (jsonError status403 [] "Cross-origin requests are not allowed.")
  | otherwise = case Map.lookup (pathInfo req) routes of
      Nothing -> respond (jsonError status404 [] "No such endpoint.")
      Just routeCfg -> case requestMethod req of
        "DELETE" -> respond (emptyResponse status204 [])
        "POST" -> handlePost routeCfg
        _ -> respond (jsonError status405 [("Allow", "POST, DELETE")] "Method not allowed. Use POST or DELETE.")
  where
    hdrs = requestHeaders req

    handlePost routeCfg
      | not (isJsonContentType (lookup "Content-Type" hdrs)) =
          respond (jsonError status415 [] "Content-Type must be application/json.")
      | not (acceptsJson (lookup "Accept" hdrs)) =
          respond (jsonError status406 [] "Accept header must allow application/json.")
      | not (protocolVersionAllowed (lookup "MCP-Protocol-Version" hdrs)) =
          respond (jsonError status400 [] "Unsupported MCP-Protocol-Version.")
      | otherwise = do
          bodyResult <- readBoundedBody maxRequestLine req
          case bodyResult of
            Nothing ->
              respond (jsonError status413 [] ("Request body exceeds " <> T.pack (show maxRequestLine) <> " bytes."))
            Just body -> do
              -- Pause Warp's 30s inactivity timer now that the request body is
              -- read, so slow tool calls (e.g. cold embedder start or large
              -- check) are not killed mid-execution.
              Warp.pauseTimeout req
              case A.eitherDecodeStrict' body of
                Left _ ->
                  respond (jsonRpcResponse status400 [] (parseErrorAnswer "the request body is not JSON"))
                Right val -> handleParsed routeCfg val

    handleParsed routeCfg val = do
      let isInit = isInitializeRequest val
          rawSession = lookup "Mcp-Session-Id" hdrs
          decodedSession = rawSession >>= \bs -> either (const Nothing) Just (decodeUtf8' bs) >>= decodeSessionId
      case (isInit, rawSession, decodedSession) of
        (False, Just _, Nothing) ->
          respond (jsonError status400 [] "Invalid Mcp-Session-Id header.")
        _ -> do
          let effectiveCfg
                | isInit = sessionConfig routeCfg val
                | Just s <- decodedSession,
                  T.null (mcpAgent routeCfg),
                  not (T.null (sessionAgent s)) =
                    routeCfg {mcpAgent = sessionAgent s}
                | otherwise = routeCfg
          ans <- answerValue effectiveCfg (run effectiveCfg) val
          case ans of
            Nothing -> respond (emptyResponse status202 [])
            Just resp -> do
              let st = responseStatus resp
              extraHdrs <-
                if isInit && st == status200
                  then do
                    let ver = negotiatedVersion resp
                        agentToStore = if T.null (mcpAgent routeCfg) then mcpAgent effectiveCfg else ""
                    sid <- mintSessionId agentToStore ver
                    pure [("Mcp-Session-Id", encodeUtf8 sid)]
                  else pure []
              respond (jsonRpcResponse st extraHdrs resp)

-- | Serve Streamable HTTP MCP on @127.0.0.1@ with graceful shutdown on
-- @SIGTERM@ and @SIGINT@.
serveHttp :: (McpTool c) => Int -> McpConfig -> Runner c -> (Int -> IO ()) -> IO ()
serveHttp port cfg run ready = serveHttpWithDrain port cfg run (pure ()) ready

-- | Total wall-clock shutdown budget (in nanoseconds) shared between Warp's
-- graceful shutdown and the post-Warp drain, leaving room for EmbedQueue
-- drain under launchd's 20 s SIGKILL limit.
totalShutdownBudgetNs :: Int
totalShutdownBudgetNs = 14 * 1000000000

-- | Like 'serveHttp', running a caller-provided drain action (such as taking
-- the store lock) after Warp stops accepting connections and before returning.
serveHttpWithDrain :: (McpTool c) => Int -> McpConfig -> Runner c -> IO () -> (Int -> IO ()) -> IO ()
serveHttpWithDrain port cfg run drain ready =
  serveHttpWithTimedDrain port cfg run (const drain) ready

-- | Internal variant of 'serveHttpWithDrain' that passes the remaining
-- shutdown budget (in microseconds) to the drain action.
serveHttpWithTimedDrain :: (McpTool c) => Int -> McpConfig -> Runner c -> (Int -> IO ()) -> (Int -> IO ()) -> IO ()
serveHttpWithTimedDrain port cfg run drain ready =
  withLoopback port $ \sock actualPort -> do
    let routes = routesFor cfg
    firedRef <- newIORef False
    shutdownStartRef <- newIORef Nothing
    let saveSignals = (,) <$> installHandler sigTERM (Catch (pure ())) Nothing <*> installHandler sigINT (Catch (pure ())) Nothing
        restoreSignals (oldTerm, oldInt) = do
          void (installHandler sigTERM oldTerm Nothing)
          void (installHandler sigINT oldInt Nothing)
    bracket saveSignals restoreSignals $ \_ ->
      bracket c_signalWatchOpen c_signalWatchClose $ \kq -> do
        let installShutdown closeSock = do
              let onSignal = do
                    firstSignal <- atomicModifyIORef' firedRef (\b -> (True, not b))
                    when firstSignal $ do
                      now <- getMonotonicTimeNSec
                      void (atomicModifyIORef' shutdownStartRef (\prev -> (maybe (Just now) Just prev, ())))
                      void (installHandler sigTERM (Catch (pure ())) Nothing)
                      void (installHandler sigINT (Catch (pure ())) Nothing)
                      closeSock
              void (installHandler sigTERM (Catch onSignal) Nothing)
              void (installHandler sigINT (Catch onSignal) Nothing)
              when (kq >= 0) $
                void $
                  forkIO $ do
                    sig <- c_signalWatchWait kq
                    when (sig > 0) onSignal
            settings =
              Warp.setHost "127.0.0.1"
                . Warp.setPort actualPort
                . Warp.setServerName ""
                . Warp.setGracefulShutdownTimeout (Just 8)
                . Warp.setInstallShutdownHandler installShutdown
                . Warp.setBeforeMainLoop (ready actualPort)
                $ Warp.defaultSettings
        Warp.runSettingsSocket settings sock (application actualPort routes run)
        started <- readIORef shutdownStartRef
        remUs <- case started of
          Nothing -> pure (totalShutdownBudgetNs `div` 1000)
          Just t0 -> do
            t1 <- getMonotonicTimeNSec
            let elapsed = fromIntegral (t1 - t0) :: Int
                remNs = max 0 (totalShutdownBudgetNs - elapsed)
            pure (remNs `div` 1000)
        drain remUs

-- | Serve a standard store over Streamable HTTP, serialising tool calls across
-- the shared SQLite cache connection. A call lets go of the lock while it waits
-- for the embedding command.
serve :: McpConfig -> Env -> Int -> (Int -> IO ()) -> IO ()
serve cfg env port ready = do
  lock <- newMVar ()
  let runner = serialised lock (\now -> runTool now (releasing lock env))
      drain remUs = do
        got <-
          if remUs <= 0
            then pure Nothing
            else timeout remUs (takeMVar lock)
        -- If an in-flight handler (such as a long `check`) outlasted the
        -- shutdown deadline, skip closing SQLite so we do not pull the
        -- connection out from under the live thread right before exit.
        case got of
          Nothing -> detachCache (envCache env)
          Just () -> pure ()
  serveHttpWithTimedDrain port cfg runner drain ready

-- | Serve a checkpoint replica over Streamable HTTP.
serveReplica :: McpConfig -> Topics.LocalReplica -> Int -> (Int -> IO ()) -> IO ()
serveReplica cfg local port ready =
  serveHttp port cfg (\now -> runReplicaTool now local) ready

-- Helpers ---------------------------------------------------------------

isJsonContentType :: Maybe ByteString -> Bool
isJsonContentType Nothing = False
isJsonContentType (Just raw) =
  let media = BC.map toLower . stripSpace . fst $ BC.break (== ';') raw
   in media == "application/json"

acceptsJson :: Maybe ByteString -> Bool
acceptsJson Nothing = True
acceptsJson (Just raw) =
  any allowed (BC.split ',' raw)
  where
    allowed part =
      let media = BC.map toLower . stripSpace . fst $ BC.break (== ';') part
       in media `elem` ["application/json", "application/*", "*/*"]

protocolVersionAllowed :: Maybe ByteString -> Bool
protocolVersionAllowed Nothing = True
protocolVersionAllowed (Just raw) = case decodeUtf8' raw of
  Right v -> v `elem` httpSupportedVersions
  Left _ -> False

stripSpace :: ByteString -> ByteString
stripSpace = BC.dropWhile isSpace . fst . BC.spanEnd isSpace
  where
    isSpace c = c == ' ' || c == '\t'

readBoundedBody :: Int -> Request -> IO (Maybe ByteString)
readBoundedBody limit req = case requestBodyLength req of
  KnownLength len | len > fromIntegral limit -> pure Nothing
  _ -> go [] 0
  where
    go revChunks total = do
      chunk <- getRequestBodyChunk req
      if BS.null chunk
        then pure (Just (BS.concat (reverse revChunks)))
        else
          let nextTotal = total + BS.length chunk
           in if nextTotal > limit
                then pure Nothing
                else go (chunk : revChunks) nextTotal

isInitializeRequest :: Value -> Bool
isInitializeRequest (Object o) = KM.lookup "method" o == Just (String "initialize")
isInitializeRequest _ = False

negotiatedVersion :: Value -> Text
negotiatedVersion (Object o)
  | Just (Object r) <- KM.lookup "result" o,
    Just (String v) <- KM.lookup "protocolVersion" r =
      v
negotiatedVersion _ = case httpSupportedVersions of
  (v : _) -> v
  [] -> "2025-03-26"

responseStatus :: Value -> Status
responseStatus (Object o)
  | Just (Object e) <- KM.lookup "error" o,
    Just (Number c) <- KM.lookup "code" e,
    c == (-32700) || c == (-32600) =
      status400
responseStatus _ = status200

jsonError :: Status -> [(ByteString, ByteString)] -> Text -> Response
jsonError st extra = toWai . withHeaders extra . errorResponse (statusCode st)

jsonRpcResponse :: Status -> [(ByteString, ByteString)] -> Value -> Response
jsonRpcResponse st extra = toWai . withHeaders extra . jsonResponse (statusCode st)

emptyResponse :: Status -> [(ByteString, ByteString)] -> Response
emptyResponse st extra = toWai (WebResponse (statusCode st) (extra <> securityHeaders) "")
