-- | The HTTP server of the web UI: @akyuu serve@.
--
-- = Threat model
--
-- This is a local tool for a person who tests a store. It has no login and
-- no TLS. Its safety comes from these rules:
--
-- * It listens on 127.0.0.1 only, never on all addresses. Another machine
--   cannot connect. "Akyuu.Web.Http" checks the address of the socket after the bind,
--   and stops if it is not a loopback address.
-- * It only reads. Every endpoint is a @GET@, and any other method gets
--   @405@ (see "Akyuu.Web.Api"). There is no endpoint that writes.
-- * It never serves a file by its path. The page is in the binary
--   ("Akyuu.Web.Page"), and the API returns JSON that it makes itself.
-- * It answers only a request whose @Host@ header is the address of the
--   server ('Akyuu.Web.Http.hostAllowed'). A web page on another site that a browser opens
--   cannot then use DNS rebinding to read the store through this server.
--   The answers send no CORS headers, so a page of another origin cannot
--   read them either, and a request that such a page makes to the API gets
--   @403@ ('Akyuu.Web.Http.siteAllowed').
-- * The page puts the text of a memory into the DOM as text, never as HTML.
--   A memory body is untrusted: an agent wrote it.
--
-- Any program of the same user on the same machine can read the store
-- through the server. It can also read the files of the store, so this adds
-- nothing.
--
-- The server answers one request at a time. The SQLite connection of the
-- cache is shared, and two transactions on one connection cannot run at
-- once. Only the embedding command of a search runs beside other requests.
module Akyuu.Web.Server
  ( defaultPort,
    serve,
    application,
  )
where

import Akyuu.Error (AkyuuError)
import Akyuu.Ops (Env, releasing)
import Akyuu.Web.Api (Endpoint, route, runEndpoint)
import Akyuu.Web.Http (readOnlyApplication, serveReadOnly)
import Control.Concurrent.MVar (newMVar, withMVar)
import Data.Aeson (Value)
import Network.Wai (Application)

-- | The port of @akyuu serve@ when no @--port@ is given.
defaultPort :: Int
defaultPort = 7420

-- | Serve the UI of a store on 127.0.0.1, until the program is stopped
-- ('serveReadOnly').
serve :: Env -> Int -> (Int -> IO ()) -> IO ()
serve env port ready = do
  lock <- newMVar ()
  serveReadOnly port (route (\e -> withMVar lock (\_ -> runEndpoint (releasing lock env) e))) ready

-- | The WAI application of the server on this port, with this runner of the
-- endpoints.
application :: Int -> (Endpoint -> IO (Either AkyuuError Value)) -> Application
application port run = readOnlyApplication port (route run)
