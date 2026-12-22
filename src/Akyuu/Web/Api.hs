-- | The HTTP API of the web UI, as pure functions.
--
-- This module does not know the HTTP server: see "Akyuu.Web.Http" for the
-- types of a request and an answer.
--
-- 'route' takes the function that answers an 'Endpoint' as an argument, like
-- 'Akyuu.MCP.handleMessage' takes the runner of a tool. A test can pass a
-- pure function, and check the routes, the parameters and the error codes
-- without a store. 'runEndpoint' is the real function.
--
-- Every endpoint is a @GET@ and only reads (see "Akyuu.Web.Read"). Any
-- other method gets @405@. The endpoints:
--
-- > /                       the page (also /index.html)
-- > /api/stats              counts and the newest file time, to poll
-- > /api/graph              ?focus=ID &hops=N &limit=N &all=1
-- > /api/memory/ID          ID can be the start of an id
-- > /api/refs
-- > /api/pages              the wiki pages (current refs and their bodies)
-- > /api/search             ?q=WORDS &limit=N &hops=N
-- > /api/gc/plan
-- > /api/gc/explain/ID
-- > /api/trash              the trash, the tombstones and the pins
-- > /api/verify             the verify report and the cache drift
-- > /api/check              health findings from Akyuu.Check
module Akyuu.Web.Api
  ( -- * Endpoints
    Endpoint (..),
    RouteError (..),
    parseEndpoint,
    statusOf,

    -- * Answers
    route,
    runEndpoint,
  )
where

import Akyuu.Error (AkyuuError (AmbiguousPrefix, BadField, BadId, BadIdSpec, BadInput, BadName, NoSuchPrefix, Pruned, StoreFailed), describe)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Ops (Env, IdSpec, parseIdSpec)
import Akyuu.Query (SearchOptions (searchHops, searchLimit), defaultSearchOptions)
import Akyuu.Store (StoreError (NotFound))
import Akyuu.Web.Http (WebRequest (reqMethod, reqPath, reqQuery), WebResponse, boundedInt, errorResponse, htmlResponse, jsonResponse, wrongMethod)
import Akyuu.Web.Model (Window (Window, winAll, winFocus, winHops, winLimit), defaultWindow, statsJSON)
import Akyuu.Web.Page (indexPage)
import Akyuu.Web.Read (readCheck, readExplain, readGraph, readMemory, readPages, readPlan, readRefs, readSearch, readStats, readTrash, readVerify)
import Data.Aeson (Value, object)
import Data.Bifunctor (first)
import Data.Text (Text)
import Data.Text qualified as T

-- Endpoints ----------------------------------------------------------------

-- | What a request asks for, with its parameters checked.
data Endpoint
  = PageEndpoint
  | StatsEndpoint
  | GraphEndpoint Window
  | MemoryEndpoint IdSpec
  | RefsEndpoint
  | PagesEndpoint
  | SearchEndpoint SearchOptions Text
  | PlanEndpoint
  | ExplainEndpoint Id
  | TrashEndpoint
  | VerifyEndpoint
  | CheckEndpoint
  deriving (Eq, Show)

-- | Why a request has no endpoint.
data RouteError
  = -- | The method is not @GET@.
    WrongMethod
  | -- | No endpoint has this path.
    NoRoute
  | -- | A parameter is wrong. The text says why.
    BadParam Text
  deriving (Eq, Show)

-- | Find the endpoint of a request, and check its parameters. This function
-- is pure.
--
-- A trailing @/@ in the path is ignored. A parameter that the endpoint does
-- not know is ignored. If a parameter comes twice, the first one counts.
parseEndpoint :: WebRequest -> Either RouteError Endpoint
parseEndpoint req
  | reqMethod req /= "GET" = Left WrongMethod
  | otherwise = case path of
      [] -> Right PageEndpoint
      ["index.html"] -> Right PageEndpoint
      ["api", "stats"] -> Right StatsEndpoint
      ["api", "graph"] -> GraphEndpoint <$> window
      ["api", "memory", t] -> MemoryEndpoint <$> first (BadParam . describe) (parseIdSpec t)
      ["api", "refs"] -> Right RefsEndpoint
      ["api", "pages"] -> Right PagesEndpoint
      ["api", "search"] -> search
      ["api", "gc", "plan"] -> Right PlanEndpoint
      ["api", "gc", "explain", t] -> ExplainEndpoint <$> wholeId t
      ["api", "trash"] -> Right TrashEndpoint
      ["api", "verify"] -> Right VerifyEndpoint
      ["api", "check"] -> Right CheckEndpoint
      _ -> Left NoRoute
  where
    path = case reverse (reqPath req) of
      "" : rest -> reverse rest
      _ -> reqPath req
    param k = case [v | (n, v) <- reqQuery req, n == k] of
      (v : _) -> Just (maybe "" id v)
      [] -> Nothing
    int k lo hi d = case param k of
      Nothing -> Right d
      Just t -> maybe (Left (BadParam ("The parameter '" <> k <> "' must be a whole number from " <> tshow lo <> " to " <> tshow hi <> "."))) Right (boundedInt lo hi t)
    flag k = maybe False (`elem` ["1", "true", "yes", ""]) (param k)
    wholeId t = first (\e -> BadParam (describe (BadId t e))) (Id.parse t)
    window = do
      focus <- traverse wholeId (param "focus")
      hops <- int "hops" 0 10 (winHops defaultWindow)
      limit <- int "limit" 1 100000 (winLimit defaultWindow)
      pure Window {winFocus = focus, winHops = hops, winLimit = limit, winAll = flag "all"}
    search = do
      q <- maybe (Left (BadParam "The parameter 'q' is missing.")) Right (param "q")
      if T.null (T.strip q)
        then Left (BadParam "The parameter 'q' must have at least one word.")
        else do
          limit <- int "limit" 1 100 (searchLimit defaultSearchOptions)
          hops <- int "hops" 0 5 (searchHops defaultSearchOptions)
          pure (SearchEndpoint defaultSearchOptions {searchLimit = limit, searchHops = hops} q)
    tshow = T.pack . show

-- | The HTTP status for an error of an operation. A thing that is not there
-- is @404@, a thing that GC deleted is @410@, bad input is @400@, and the
-- rest is @500@.
statusOf :: AkyuuError -> Int
statusOf e = case e of
  StoreFailed (NotFound _) -> 404
  NoSuchPrefix _ -> 404
  Pruned {} -> 410
  BadId _ _ -> 400
  BadIdSpec _ -> 400
  AmbiguousPrefix _ _ -> 400
  BadName _ _ -> 400
  BadField _ _ -> 400
  BadInput _ -> 400
  _ -> 500

-- Answers ------------------------------------------------------------------

-- | Answer one request.
--
-- The first argument answers an endpoint. It is not called for the page, or
-- for a request that has no endpoint:
--
-- * A method other than @GET@ gets @405@, with @Allow: GET@.
-- * A path with no endpoint gets @404@.
-- * A bad parameter gets @400@.
--
-- An error of the operation gets the status of 'statusOf'. Every error has a
-- JSON body @{"error": "…"}@ with the text of 'describe'.
route :: (Monad m) => (Endpoint -> m (Either AkyuuError Value)) -> WebRequest -> m WebResponse
route run req = case parseEndpoint req of
  Left WrongMethod -> pure (wrongMethod "GET" "Only GET is allowed. This server only reads.")
  Left NoRoute -> pure (errorResponse 404 "There is nothing at this path.")
  Left (BadParam t) -> pure (errorResponse 400 t)
  Right PageEndpoint -> pure (htmlResponse indexPage)
  Right e -> either (\err -> errorResponse (statusOf err) (describe err)) (jsonResponse 200) <$> run e

-- | Answer an endpoint from an open store. See "Akyuu.Web.Read".
runEndpoint :: Env -> Endpoint -> IO (Either AkyuuError Value)
runEndpoint env e = case e of
  PageEndpoint -> pure (Right (object []))
  StatsEndpoint -> fmap statsJSON <$> readStats env
  GraphEndpoint w -> readGraph env w
  MemoryEndpoint spec -> readMemory env spec
  RefsEndpoint -> readRefs env
  PagesEndpoint -> readPages env
  SearchEndpoint o q -> readSearch env o q
  PlanEndpoint -> readPlan env
  ExplainEndpoint i -> readExplain env i
  TrashEndpoint -> readTrash env
  VerifyEndpoint -> readVerify env
  CheckEndpoint -> readCheck env
