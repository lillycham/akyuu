-- | The connections of a shared MCP server, and which call can use which one.
--
-- A SQLite connection runs one transaction at a time, so a server with one
-- connection answers one call at a time, and a slow call holds up all others.
-- Here there are three lanes, each with its own connections:
--
-- * 'Reading' has some connections ('defaultReaders'), so that many reads run
--   at once.
-- * 'Writing' has one, so the writes of this process run one after the other.
--   They would do that anyway, on the lock of the store ("Akyuu.Mutation"), but
--   that lock gives up after a second. A queue here does not.
-- * 'Checking' has one. A @check@ reads the whole store and can take seconds.
--   In its own lane it holds up only another @check@.
--
-- The connections are siblings ('Akyuu.Cache.openSibling'), so the lanes share
-- one index of the store and one graph.
--
-- A call that waits for the embedding command gives its connection back first
-- ('Akyuu.Ops.envOutside'), and then goes on with any free one of the lane. A
-- slow model then holds no connection.
module Akyuu.MCP.Pool
  ( Pool,
    Lane (..),
    laneOf,
    defaultReaders,
    withPool,
    withSlot,
    runPooled,
    drain,
  )
where

import Akyuu.Cache (Cache, CacheError, closeCache, detachCache, openSibling, viaCache)
import Akyuu.MCP.Call (ToolCall (CallAdd, CallAddRef, CallAddTo, CallAmend, CallAppend, CallCheck, CallCompare, CallContext, CallGet, CallLog, CallNeighbours, CallNote, CallRecallQuery, CallRecallTopic, CallRefGet, CallRefList, CallRefSet, CallRemember, CallReplace, CallReview, CallRevise, CallSearch, CallSourceShow, CallSummarise, CallSupersede, CallUnfold))
import Akyuu.MCP.Config (McpConfig)
import Akyuu.MCP.Protocol (logLine)
import Akyuu.MCP.Run (runTool)
import Akyuu.MCP.Tool (ToolResult (resultText))
import Akyuu.Ops (Env (envCache, envOutside, envStore), IdSpec)
import Akyuu.Store (storeRoot)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (STM, TVar, atomically, check, modifyTVar', newTVarIO, readTVar, registerDelay, retry, writeTVar)
import Control.Exception (bracket, evaluate, mask)
import Control.Monad (forM, unless, void, when)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text qualified as T
import GHC.Clock (getMonotonicTimeNSec)

-- | What a call does to the store, which says where it queues.
data Lane = Reading | Writing | Checking
  deriving (Eq, Show, Enum, Bounded)

-- | The lane of a call. There is no default case: a new tool must choose.
laneOf :: ToolCall i -> Lane
laneOf c = case c of
  CallAdd _ -> Writing
  CallAddRef _ _ -> Writing
  CallSupersede {} -> Writing
  CallReview _ -> Writing
  CallAmend {} -> Writing
  CallRefSet {} -> Writing
  CallAppend _ _ -> Writing
  CallSummarise {} -> Writing
  CallNote {} -> Writing
  CallRemember _ -> Writing
  CallAddTo _ _ -> Writing
  CallRevise _ _ -> Writing
  CallReplace _ -> Writing
  CallCheck {} -> Checking
  CallGet _ -> Reading
  CallSearch {} -> Reading
  CallNeighbours _ -> Reading
  CallCompare _ _ -> Reading
  CallRefGet _ _ -> Reading
  CallRefList -> Reading
  CallLog _ -> Reading
  CallUnfold _ -> Reading
  CallSourceShow {} -> Reading
  CallContext _ -> Reading
  CallRecallQuery _ _ -> Reading
  CallRecallTopic _ -> Reading

-- | How many reads run at once. The server uses at most this many cores too.
defaultReaders :: Int
defaultReaders = 4

-- | The connections of one lane.
data Slots = Slots
  { -- | The free ones. The one that was used last is first, because its pages
    -- are still in memory.
    slotsFree :: !(TVar [Cache]),
    -- | How many there are, free or in use. 'drain' takes them away.
    slotsOwned :: !(TVar Int),
    -- | How many 'withSlot' calls are in flight on this lane, including calls
    -- currently inside 'envOutside' without a checked-out connection.
    slotsInFlight :: !(TVar Int),
    -- | The queue of the callers that wait. An 'MVar' is fair, and a retry of
    -- 'STM' is not.
    slotsTurn :: !(MVar ())
  }

data Pool = Pool
  { poolEnv :: Env,
    poolSlots :: Lane -> Slots
  }

-- | Open the lanes on a store, with this many readers, and run an action. The
-- connection of the 'Env' becomes the one that the lanes sync with, so use the
-- 'Env' only through the pool until the action ends.
--
-- At the end, a connection that a call still uses is left open ('drain').
withPool :: Int -> Env -> (Pool -> IO a) -> IO (Either CacheError a)
withPool readers env act =
  bracket open (either (const (pure ())) (void . drain 0)) (either (pure . Left) (fmap Right . act))
  where
    open = do
      reading <- openSlots (max 1 readers)
      writing <- openSlots 1
      checking <- openSlots 1
      case (,,) <$> reading <*> writing <*> checking of
        Right (r, w, c) ->
          pure . Right . Pool env $ \lane -> case lane of
            Reading -> r
            Writing -> w
            Checking -> c
        Left e -> do
          mapM_ (either (const (pure ())) closeFree) [reading, writing, checking]
          pure (Left e)
    openSlots n = go n []
      where
        go :: Int -> [Cache] -> IO (Either CacheError Slots)
        go 0 cs = Right <$> (Slots <$> newTVarIO cs <*> newTVarIO n <*> newTVarIO 0 <*> newMVar ())
        go k cs = do
          r <- openSibling (storeRoot (envStore env)) (envCache env)
          case r of
            Left e -> mapM_ closeCache cs >> pure (Left e)
            Right c -> go (k - 1) (c : cs)
    closeFree s = mapM_ closeCache =<< atomically (snd <$> confiscate s)

-- | Run an action with a connection of a lane. It waits for a free one, in
-- the order of the callers.
--
-- 'envOutside' of the 'Env' gives the connection back while it runs its
-- action. If that action throws, the call has no connection any more, and a
-- query then throws too.
withSlot :: Pool -> Lane -> (Env -> IO a) -> IO a
withSlot pool lane act = bracket acquire release $ \held ->
  act env {envCache = viaCache (envCache env) (inUse held), envOutside = outside held}
  where
    env = poolEnv pool
    slots = poolSlots pool lane

    acquire = do
      c <- withMVar (slotsTurn slots) $ \_ -> atomically $ do
        free <- readTVar (slotsFree slots)
        case free of
          [] -> retry
          x : xs -> do
            writeTVar (slotsFree slots) xs
            modifyTVar' (slotsInFlight slots) (+ 1)
            pure x
      newIORef (Just c)

    release held = do
      giveBack held
      atomically (modifyTVar' (slotsInFlight slots) (subtract 1))

    take' = withMVar (slotsTurn slots) $ \_ -> atomically $ do
      free <- readTVar (slotsFree slots)
      case free of
        [] -> retry
        c : cs -> c <$ writeTVar (slotsFree slots) cs

    -- This does not block, so an exception cannot come in between.
    giveBack held = do
      c <- readIORef held
      writeIORef held Nothing
      mapM_ (\x -> atomically (modifyTVar' (slotsFree slots) (x :))) c

    outside :: IORef (Maybe Cache) -> IO b -> IO b
    outside held slow = mask $ \restore -> do
      had <- readIORef held
      case had of
        Nothing -> restore slow
        Just _ -> do
          giveBack held
          r <- restore slow
          writeIORef held . Just =<< restore take'
          pure r

    inUse held = maybe (ioError (userError "A call used the cache after it gave its connection back.")) pure =<< readIORef held

-- | Run a tool call in its lane. A wait that a person could notice is logged,
-- after the connection is back, so that a blocked stderr holds up nobody.
runPooled :: Pool -> McpConfig -> ToolCall IdSpec -> IO ToolResult
runPooled pool cfg call = do
  t0 <- getMonotonicTimeNSec
  (waitMs, res) <- withSlot pool lane $ \env -> do
    t1 <- getMonotonicTimeNSec
    r <- runTool cfg env call
    -- The text is lazy. Without this, the work of a @check@ would run after
    -- its connection is back, and two checks would run at once.
    _ <- evaluate (T.length (resultText r))
    pure ((t1 - t0) `div` 1000000, r)
  when (waitMs >= 100) $
    logLine ("akyuu mcp: waited " <> T.pack (show waitMs) <> "ms for " <> what)
  pure res
  where
    lane = laneOf call
    what = case lane of
      Reading -> "a free reader"
      Writing -> "the writes before it"
      Checking -> "the check before it"

-- | End the pool: wait at most this many microseconds until no call uses a
-- connection, and close the connections. The result says whether all of them
-- are closed.
--
-- The wait is for all lanes together, so a caller gives one budget for the
-- whole. A connection that is still in use at the end of it stays open, and so
-- does the one of the 'Env' ('detachCache'), because that call can be in a sync
-- on it. SQLite must not close a connection under a live call. The process ends
-- soon after, and the system closes the files.
--
-- A call that waits for a connection after this gets none. A second 'drain'
-- looks only at what the first one left.
drain :: Int -> Pool -> IO Bool
drain micros pool = do
  late <- registerDelay (max 0 micros)
  (quiet, idle) <- atomically $ do
    home <- and <$> forM lanes allHome
    expired <- readTVar late
    check (home || expired)
    taken <- forM lanes confiscate
    pure (all fst taken, concatMap snd taken)
  -- Before the first close: an exception in between must not leave the 'Env'
  -- to be closed under a call.
  unless quiet (detachCache (envCache (poolEnv pool)))
  mapM_ closeCache idle
  pure quiet
  where
    lanes = map (poolSlots pool) [minBound .. maxBound]
    allHome s = do
      inFlight <- readTVar (slotsInFlight s)
      owned <- readTVar (slotsOwned s)
      free <- length <$> readTVar (slotsFree s)
      pure (inFlight == 0 && owned == free)

-- | Take the free connections of a lane for good. The result also says whether
-- that was all of them and no call is still in flight (including in 'envOutside').
confiscate :: Slots -> STM (Bool, [Cache])
confiscate s = do
  free <- readTVar (slotsFree s)
  owned <- readTVar (slotsOwned s)
  inFlight <- readTVar (slotsInFlight s)
  writeTVar (slotsFree s) []
  writeTVar (slotsOwned s) (owned - length free)
  pure (inFlight == 0 && owned == length free, free)
