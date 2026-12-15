{-# LANGUAGE OverloadedStrings #-}

-- | Bounded background worker for optional post-write embeddings in the MCP
-- server. Store and ref writes are durable before a job is offered; this
-- queue only decouples the external embedding command and vector SQLite write
-- from the synchronous stdio reply path.
module Akyuu.EmbedQueue
  ( EmbedQueue,
    defaultCapacity,
    defaultDrainTimeoutMicros,
    defaultJoinTimeoutMicros,
    withEmbedQueue,
    withEmbedQueueOptions,
    offer,
    settle,
    settleSmall,
  )
where

import Akyuu.Embed (Embedder, chunksFor, embedChunksOptionalStatus)
import Akyuu.Fs (ignoreIO)
import Akyuu.Id (Id)
import Control.Concurrent (ThreadId, forkIO, forkIOWithUnmask, killThread)
import Control.Concurrent.MVar (MVar, newEmptyMVar, putMVar, readMVar)
import Control.Concurrent.STM (TBQueue, TVar, atomically, isFullTBQueue, modifyTVar', newTBQueueIO, newTVarIO, readTVar, retry, tryReadTBQueue, writeTBQueue, writeTVar)
import Control.Exception (SomeAsyncException, SomeException, displayException, evaluate, finally, fromException, mask, onException, tryJust, uninterruptibleMask_)
import Control.Monad (unless, void, when)
import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import System.IO (hFlush, stderr)
import System.Timeout (timeout)

-- | One memory waiting to be embedded. Chunks are split and copied on enqueue
-- so large original bodies are not retained in memory while queued.
data Job = Job !Id ![Text]

-- | A bounded single-worker queue for best-effort embeddings.
data EmbedQueue = EmbedQueue
  { eqJobs :: !(TBQueue Job),
    eqPending :: !(TVar Int),
    eqOpen :: !(TVar Bool),
    eqStopped :: !(TVar Bool),
    eqHealthy :: !(TVar Bool),
    eqEmbedder :: !Embedder,
    eqDone :: !(MVar ()),
    eqWorker :: !ThreadId
  }

-- | Maximum number of queued memories before new jobs are dropped.
defaultCapacity :: Int
defaultCapacity = 32

-- | Maximum time to drain queued jobs on normal EOF shutdown (2 seconds).
defaultDrainTimeoutMicros :: Int
defaultDrainTimeoutMicros = 2000000

-- | Maximum time to wait for worker subprocess cleanup after cancellation (1 second).
defaultJoinTimeoutMicros :: Int
defaultJoinTimeoutMicros = 1000000

-- | Run an action with a background embedding worker using default bounds.
-- Normal return closes the queue, drains up to 'defaultDrainTimeoutMicros',
-- cancels any remaining work, and waits up to 'defaultJoinTimeoutMicros' for
-- cleanup. An exception (including cancellation or SIGTERM) skips the drain
-- and cancels and joins the worker immediately.
withEmbedQueue :: FilePath -> Embedder -> (EmbedQueue -> IO a) -> IO a
withEmbedQueue = withEmbedQueueOptions defaultCapacity defaultDrainTimeoutMicros defaultJoinTimeoutMicros

-- | Like 'withEmbedQueue', with explicit capacity, drain timeout, and join timeout.
withEmbedQueueOptions :: Int -> Int -> Int -> FilePath -> Embedder -> (EmbedQueue -> IO a) -> IO a
withEmbedQueueOptions cap drainMicros joinMicros path embedder action =
  mask $ \restore -> do
    q <- newTBQueueIO (fromIntegral (max 1 cap))
    pending <- newTVarIO 0
    openVar <- newTVarIO True
    stoppedVar <- newTVarIO False
    healthyVar <- newTVarIO True
    done <- newEmptyMVar
    let finishWorker = uninterruptibleMask_ $ do
          atomically (writeTVar stoppedVar True)
          putMVar done ()
    tid <- forkIOWithUnmask $ \unmask ->
      flip finally finishWorker $
        workerLoop unmask q pending openVar healthyVar path embedder
    let eq =
          EmbedQueue
            { eqJobs = q,
              eqPending = pending,
              eqOpen = openVar,
              eqStopped = stoppedVar,
              eqHealthy = healthyVar,
              eqEmbedder = embedder,
              eqDone = done,
              eqWorker = tid
            }
    result <- restore (action eq) `onException` shutdownNow eq joinMicros
    shutdownGraceful restore eq drainMicros joinMicros
    pure result

-- | Non-blocking enqueue. Returns 'True' if accepted, or 'False' if the queue
-- is full or closed (logging a warning to stderr when full).
offer :: EmbedQueue -> Id -> Text -> IO Bool
offer eq i body = do
  let !chunks = map T.copy (chunksFor (eqEmbedder eq) body)
  _ <- evaluate (foldr seq () chunks)
  status <- atomically $ do
    open <- readTVar (eqOpen eq)
    stopped <- readTVar (eqStopped eq)
    if not open || stopped
      then pure OfferClosed
      else do
        full <- isFullTBQueue (eqJobs eq)
        if full
          then pure OfferFull
          else do
            writeTBQueue (eqJobs eq) (Job i chunks)
            modifyTVar' (eqPending eq) (+ 1)
            pure OfferAccepted
  when (status == OfferFull) $
    logStderr "akyuu mcp: embedding queue full; run akyuu embed"
  pure (status == OfferAccepted)

data OfferStatus = OfferAccepted | OfferFull | OfferClosed
  deriving (Eq)

-- | Wait up to @micros@ microseconds for all queued and in-flight jobs to
-- finish (or for the worker to exit). Returns 'True' if settled within the
-- deadline.
settle :: EmbedQueue -> Int -> IO Bool
settle eq micros
  | micros <= 0 = atomically isSettled
  | otherwise = do
      r <- timeout micros $ atomically $ do
        done <- isSettled
        unless done retry
      pure (r == Just ())
  where
    isSettled = do
      p <- readTVar (eqPending eq)
      s <- readTVar (eqStopped eq)
      pure (p == 0 || s)

-- | Wait up to @micros@ microseconds only when the backlog is small (at most
-- @maxPending@ jobs) and the embedder is healthy (last completed job did not
-- fail or time out). Avoids stalling interactive reads behind a large backlog
-- or a failing model server.
settleSmall :: EmbedQueue -> Int -> Int -> IO Bool
settleSmall eq maxPending micros = do
  shouldWait <- atomically $ do
    p <- readTVar (eqPending eq)
    s <- readTVar (eqStopped eq)
    h <- readTVar (eqHealthy eq)
    pure (p > 0 && not s && p <= maxPending && h)
  if shouldWait then settle eq micros else pure True

shutdownNow :: EmbedQueue -> Int -> IO ()
shutdownNow eq joinMicros = do
  atomically (writeTVar (eqOpen eq) False)
  -- Deliver killThread asynchronously so joinMicros also bounds a worker
  -- blocked inside a safe FFI call (e.g. SQLite commit or WAL checkpoint).
  void (forkIO (killThread (eqWorker eq)))
  void (timeout joinMicros (readMVar (eqDone eq)))

shutdownGraceful :: (forall b. IO b -> IO b) -> EmbedQueue -> Int -> Int -> IO ()
shutdownGraceful restore eq drainMicros joinMicros = do
  atomically (writeTVar (eqOpen eq) False)
  let finish = do
        void (forkIO (killThread (eqWorker eq)))
        void (timeout joinMicros (readMVar (eqDone eq)))
  void (restore (settle eq drainMicros)) `finally` finish

workerLoop ::
  (forall b. IO b -> IO b) ->
  TBQueue Job ->
  TVar Int ->
  TVar Bool ->
  TVar Bool ->
  FilePath ->
  Embedder ->
  IO ()
workerLoop unmask q pending openVar healthyVar path embedder = go
  where
    go = do
      -- Stay masked across dequeue so no async exception can land between
      -- tryReadTBQueue and entering finally. Blocking STM retry remains
      -- interruptible while masked.
      mjob <- atomically $ do
        m <- tryReadTBQueue q
        case m of
          Just job -> pure (Just job)
          Nothing -> do
            open <- readTVar openVar
            if open then retry else pure Nothing
      case mjob of
        Nothing -> pure ()
        Just (Job i chunks) -> do
          r <-
            tryJust notAsync (unmask (embedChunksOptionalStatus path embedder i chunks))
              `finally` atomically (modifyTVar' pending (subtract 1))
          case r of
            Right ok -> atomically (writeTVar healthyVar ok)
            Left e -> do
              atomically (writeTVar healthyVar False)
              logStderr ("akyuu mcp: background embed failed: " <> T.pack (displayException e))
          go

notAsync :: SomeException -> Maybe SomeException
notAsync e = case fromException e :: Maybe SomeAsyncException of
  Just _ -> Nothing
  Nothing -> Just e

logStderr :: Text -> IO ()
logStderr t = ignoreIO (BS.hPut stderr (encodeUtf8 (t <> "\n")) >> hFlush stderr)
