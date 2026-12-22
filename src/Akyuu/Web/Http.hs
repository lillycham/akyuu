-- | What the local HTTP servers share: the web UI ("Akyuu.Web.Server"), the
-- replica browser ("Akyuu.Sync.Web") and MCP over HTTP ("Akyuu.MCP.Http").
--
-- A server listens on 127.0.0.1 only ('withLoopback'), and answers only a
-- request whose @Host@ header is its own address ('hostAllowed'). A page of
-- another site cannot then use DNS rebinding to reach it. The browsers also
-- refuse an API request that a page of another site makes ('siteAllowed').
--
-- The two browsers are functions from a 'WebRequest' to a 'WebResponse', so a
-- test can call them with no HTTP server. 'readOnlyApplication' adds the guard.
module Akyuu.Web.Http
  ( -- * Requests and responses
    WebRequest (..),
    WebResponse (..),
    securityHeaders,
    jsonResponse,
    errorResponse,
    wrongMethod,
    htmlResponse,
    withHeaders,
    boundedInt,

    -- * The server
    withLoopback,
    loopbackPort,
    hostAllowed,
    hostRefused,
    siteAllowed,
    readOnlyApplication,
    serveReadOnly,
    toWebRequest,
    toWai,
  )
where

import Control.Exception (bracket)
import Data.Aeson (Value, object, (.=))
import Data.Aeson qualified as A
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Streaming.Network (bindPortTCP)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text.Read qualified as TR
import Network.HTTP.Types (queryToQueryText)
import Network.Socket (SockAddr (SockAddrInet), Socket, close, getSocketName, hostAddressToTuple)
import Network.Wai (Application, Request, Response, pathInfo, queryString, requestHeaderHost, requestHeaders, requestMethod, responseLBS)
import Network.Wai.Handler.Warp qualified as Warp

-- Requests and responses -------------------------------------------------

-- | A request, as the server gives it.
data WebRequest = WebRequest
  { -- | The method, for example @GET@.
    reqMethod :: ByteString,
    -- | The parts of the path, decoded. @/api/stats@ is @["api", "stats"]@.
    reqPath :: [Text],
    -- | The query parameters, decoded, in order. A name with no @=@ has
    -- 'Nothing'.
    reqQuery :: [(Text, Maybe Text)]
  }
  deriving (Eq, Show)

-- | An answer.
data WebResponse = WebResponse
  { resStatus :: Int,
    resHeaders :: [(ByteString, ByteString)],
    resBody :: BL.ByteString
  }
  deriving (Eq, Show)

-- | The headers of every answer.
--
-- The page is a local tool, but a browser also runs other pages. These
-- headers stop the browser from guessing a type, from sending the address
-- to other sites, from putting the page in a frame, and from loading any
-- script, style or connection from another origin. The script and the style
-- are inline in the page, so the policy allows inline code. The page puts
-- data in the DOM only as text, never as HTML.
securityHeaders :: [(ByteString, ByteString)]
securityHeaders =
  [ ("Cache-Control", "no-store"),
    ("X-Content-Type-Options", "nosniff"),
    ("Referrer-Policy", "no-referrer"),
    ("X-Frame-Options", "DENY"),
    ( "Content-Security-Policy",
      "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; \
      \connect-src 'self'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    )
  ]

typed :: ByteString -> Int -> BL.ByteString -> WebResponse
typed kind status = WebResponse status (("Content-Type", kind <> "; charset=utf-8") : securityHeaders)

jsonResponse :: Int -> Value -> WebResponse
jsonResponse status = typed "application/json" status . A.encode

-- | An error as JSON: @{"error": "…"}@.
errorResponse :: Int -> Text -> WebResponse
errorResponse status why = jsonResponse status (object ["error" .= why])

-- | A method that the path does not have (@405@): the methods that it has, and
-- the error.
wrongMethod :: ByteString -> Text -> WebResponse
wrongMethod allowed = withHeaders [("Allow", allowed)] . errorResponse 405

htmlResponse :: ByteString -> WebResponse
htmlResponse = typed "text/html" 200 . BL.fromStrict

withHeaders :: [(ByteString, ByteString)] -> WebResponse -> WebResponse
withHeaders more r = r {resHeaders = more <> resHeaders r}

-- | A whole number in these bounds. A number too large for an 'Int' is out of
-- them, and does not wrap.
boundedInt :: Int -> Int -> Text -> Maybe Int
boundedInt lo hi t = case TR.decimal t of
  Right (n, "") | n >= toInteger lo && n <= toInteger hi -> Just (fromInteger n)
  _ -> Nothing

-- The server ---------------------------------------------------------------

-- | Bind a port on 127.0.0.1, and run a server with the socket and the real
-- port. Port 0 means a free port that the OS chooses.
withLoopback :: Int -> (Socket -> Int -> IO a) -> IO a
withLoopback port act = bracket (bindPortTCP port "127.0.0.1") close $ \sock -> loopbackPort sock >>= act sock

-- | The port of a socket that is bound to 127.0.0.1. Any other address is
-- an error: the server must not listen where another machine can reach it.
loopbackPort :: Socket -> IO Int
loopbackPort sock = do
  addr <- getSocketName sock
  case addr of
    SockAddrInet p h | hostAddressToTuple h == (127, 0, 0, 1) -> pure (fromIntegral p)
    other -> ioError (userError ("akyuu: the socket is not on 127.0.0.1: " <> show other))

-- | Is this @Host@ header the address of the server on this port? The
-- header must be @127.0.0.1:PORT@ or @localhost:PORT@. A request with no
-- @Host@ header is refused too. This function is pure.
hostAllowed :: Int -> Maybe ByteString -> Bool
hostAllowed port h = h `elem` map Just [BC.pack ("127.0.0.1:" <> show port), BC.pack ("localhost:" <> show port)]

hostRefused :: WebResponse
hostRefused = errorResponse 403 "The Host header must be 127.0.0.1 or localhost with the port of this server."

-- | May a request with this path and this @Sec-Fetch-Site@ header run?
--
-- A page of another site cannot read an answer, but an image or a link in it can
-- still make the browser send a @GET@. That can start a slow check, or run the
-- embedding command with words that the other site chose. A browser says in this
-- header where a request comes from. The header is missing for a program such
-- as curl, which can read the store in any case. The page itself runs nothing,
-- so a link to it works from everywhere. This function is pure.
siteAllowed :: [Text] -> Maybe ByteString -> Bool
siteAllowed path from = case path of
  "api" : _ -> maybe True (`elem` ["same-origin", "none"]) from
  _ -> True

-- | The application of a browser on this port. A request with a wrong @Host@,
-- or from another site, gets @403@ and runs nothing.
readOnlyApplication :: Int -> (WebRequest -> IO WebResponse) -> Application
readOnlyApplication port answer req respond
  | not (hostAllowed port (requestHeaderHost req)) = respond (toWai hostRefused)
  | not (siteAllowed (pathInfo req) (lookup "Sec-Fetch-Site" (requestHeaders req))) =
      respond (toWai (errorResponse 403 "A page of another site cannot use this API."))
  | otherwise = answer (toWebRequest req) >>= respond . toWai

-- | Serve a browser on 127.0.0.1, until the program is stopped. The last
-- argument gets the real port, after the bind and before the first request, so
-- the caller can print the address.
serveReadOnly :: Int -> (WebRequest -> IO WebResponse) -> (Int -> IO ()) -> IO ()
serveReadOnly port answer ready = withLoopback port $ \sock p ->
  let settings =
        Warp.setHost "127.0.0.1"
          . Warp.setPort p
          . Warp.setServerName ""
          . Warp.setBeforeMainLoop (ready p)
          $ Warp.defaultSettings
   in Warp.runSettingsSocket settings sock (readOnlyApplication p answer)

toWebRequest :: Request -> WebRequest
toWebRequest r =
  WebRequest
    { reqMethod = requestMethod r,
      reqPath = pathInfo r,
      reqQuery = queryToQueryText (queryString r)
    }

toWai :: WebResponse -> Response
toWai r = responseLBS (toEnum (resStatus r)) [(fromString (BC.unpack k), v) | (k, v) <- resHeaders r] (resBody r)
