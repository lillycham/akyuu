-- | The cache: a disposable SQLite index of the store.
--
-- The store holds the truth. The cache holds only facts that can be read
-- from the store again: which memories exist, which edges they have, and a
-- full-text index of their bodies. If the cache file is lost, damaged or out
-- of date, delete it and call 'sync'. Nothing is lost.
--
-- Objects never change, so the cache never updates a row. It adds the rows
-- of a new object ('index') and removes the rows of a swept object
-- ('forget'). 'sync' does both, to make the cache match the store.
--
-- The file is @cache.sqlite@ in the root directory of the store, next to
-- @store/@ and @refs/@ (see 'cachePath').
--
-- Tables (schema version 'schemaVersion'):
--
-- > memories (rowid INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL,
-- >           kind TEXT NOT NULL, created TEXT NOT NULL, agent TEXT NOT NULL)
-- > edges    (src TEXT NOT NULL, kind TEXT NOT NULL, dst TEXT NOT NULL,
-- >           PRIMARY KEY (src, kind, dst)) WITHOUT ROWID
-- > bodies   USING fts5(body, tokenize = 'porter unicode61')
-- > bodies_vocab USING fts5vocab(bodies, 'row')   (the terms of the index)
-- > about_refs (src TEXT NOT NULL, ref TEXT NOT NULL,
-- >             PRIMARY KEY (src, ref)) WITHOUT ROWID
--
-- * @memories.id@ and @edges.src@ and @edges.dst@ hold the text form of an
--   'Id'. @edges.kind@ holds the header name of the kind, from
--   'Akyuu.Memory.edgeToHeader'.
-- * @edges.dst@ has no foreign key. An edge can point to an 'Id' that is not
--   in the store. The graph allows such a /dangling/ target.
-- * A memory without edges has a @memories@ row and no @edges@ rows. The
--   graph needs the row, to keep the memory as a node.
-- * @about_refs@ holds the about-ref links of a memory: one row for each ref
--   name. They are not edges: a link names a ref, and a reader resolves it.
-- * @bodies.rowid@ is @memories.rowid@. The table holds a copy of the body.
--   The copy has U+FFFD in place of each @\\x01@ and @\\x02@, because 'search'
--   uses these two characters as the marks of a snippet (see 'snippetOpen').
--
-- The rules of the cache:
--
-- * A change is one transaction. A call that fails changes nothing.
--   A change starts with @BEGIN IMMEDIATE@, so it takes the write lock
--   before its first read. A deferred transaction that reads and then
--   writes can fail with @BUSY@, and the busy timeout does not help.
-- * The cache does not trust itself. If the file is not a database, or its
--   @PRAGMA user_version@ is not 'schemaVersion', 'openCache' deletes the
--   file and starts again with an empty cache. There are no migrations.
-- * The cache does not touch the store. It only reads it.
--
-- Functions return @IO (Either CacheError a)@. A caller never has to catch
-- an exception from this module.
module Akyuu.Cache
  ( -- * The cache
    Cache,
    openCache,
    openSibling,
    viaCache,
    closeCache,
    detachCache,
    cachePath,
    schemaVersion,

    -- * Errors
    CacheError (..),

    -- * Rows
    index,
    forget,
    cachedIds,

    -- * Keeping up with the store
    SyncReport (..),
    sync,
    reindex,

    -- * Queries
    loadGraph,
    loadAboutRefs,
    Summary (..),
    summaries,
    summariesFor,
    firstLine,
    Hit (..),
    search,
    createdTimes,
    Correction (..),
    searchFuzzy,
    snippetOpen,
    snippetClose,
    indexedBody,
  )
where

import Akyuu.Fs (ignoreIO, tryAs)
import Akyuu.Fts (ftsQuery)
import Akyuu.Fuzzy qualified as Fuzzy
import Akyuu.Graph (Edge (Edge, kind, target), EdgeType, Graph)
import Akyuu.Graph qualified as Graph
import Akyuu.Id (Id, parse, render)
import Akyuu.Memory (Memory (memAboutRefs, memAgent, memBody, memCreated, memEdges, memKind), edgeToHeader)
import Akyuu.Refs (Name, mkName, nameText)
import Akyuu.Store (Store, StoreError (BadMemory, NotFound, StoreIO))
import Akyuu.Store qualified as Store
import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Exception (IOException, bracketOnError, onException, tryJust)
import Control.Monad (forM_, guard, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT, withExceptT)
import Data.Bifunctor (first)
import Data.Char (isAlphaNum)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isNothing)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Time.Clock.POSIX (POSIXTime, getPOSIXTime)
import Data.Word (Word64)
import Database.SQLite.Simple
  ( Connection,
    Error (ErrorCorrupt, ErrorNotADatabase),
    Only (Only),
    Query (Query),
    SQLError (sqlError),
    close,
    execute,
    execute_,
    fromOnly,
    lastInsertRowId,
    open,
    query,
    query_,
    withImmediateTransaction,
    withTransaction,
  )
import System.Directory (listDirectory, removeFile)
import System.FileLock (SharedExclusive (Exclusive), withTryFileLock)
import System.FilePath ((</>))
import System.IO.Error (isDoesNotExistError)
import System.Posix.Files (getFileStatus, isDirectory, modificationTimeHiRes, setFileMode)

-- | An open cache. The value holds the connection to the database and the
-- 'Index' that keeps the database up to date, so 'closeCache' it when you are
-- done.
--
-- One thread at a time can use a 'Cache', because two transactions on one
-- connection cannot run at once. For more threads, give each one its own
-- 'openSibling'.
data Cache = Cache
  { -- | The connection for the queries. It is an action, because a 'viaCache'
    -- looks it up at each use.
    cacheConn :: !(IO Connection),
    cacheIndex :: !Index,
    cacheSkipClose :: !(IORef Bool)
  }

-- | What writes the database, and what it remembers between the calls.
--
-- A cache and its siblings share one 'Index'. All of its fields are used only
-- while 'ixGate' is held ('withIndex'), so one 'sync' runs at a time, and the
-- next one finds the work done. This is not only to save work. A 'sync' lists
-- the store and then deletes each row that the list does not have. If two of
-- them could overlap, one with an old list would delete the row that the other
-- one just added, and a search would miss a memory that is in the store.
--
-- The state belongs to the connection next to it: @PRAGMA data_version@ says
-- what /other/ connections did, so its value means nothing on another one.
data Index = Index
  { ixConn :: !Connection,
    ixState :: !(IORef CacheState),
    ixGate :: !(MVar ())
  }

-- | Use the index of a cache, alone. The lock is not re-entrant: an action
-- must not call another function that takes it.
withIndex :: Cache -> (Index -> IO a) -> IO a
withIndex cache act = withMVar (ixGate ix) (\_ -> act ix)
  where
    ix = cacheIndex cache

-- | In-process memoisation state for the connection of one 'Index'.
data CacheState = CacheState
  { csGen :: !Word64,
    csDataVersion :: !(Maybe Int),
    csSynced :: !Bool,
    csShards :: !(Map FilePath (POSIXTime, Set Id)),
    csRecentShards :: !(Set FilePath),
    csRetryShards :: !(Set FilePath),
    -- | 'index' added a row since the last 'sync'. The object can be gone
    -- again, and then its shard lists the same names as at that sync.
    csIndexed :: !Bool,
    csCachedIds :: !(Maybe (Set Id)),
    csGraph :: !(Maybe (Word64, Graph)),
    csAboutRefs :: !(Maybe (Word64, Map Id (Set Name)))
  }

emptyCacheState :: CacheState
emptyCacheState =
  CacheState
    { csGen = 0,
      csDataVersion = Nothing,
      csSynced = False,
      csShards = Map.empty,
      csRecentShards = Set.empty,
      csRetryShards = Set.empty,
      csIndexed = False,
      csCachedIds = Nothing,
      csGraph = Nothing,
      csAboutRefs = Nothing
    }

-- | Why a cache function failed.
data CacheError
  = -- | SQLite gave an error.
    CacheSQL SQLError
  | -- | The disk gave an error. 'openCache' returns this if the lock file
    -- cannot be made, for example if the directory does not exist.
    CacheIO IOException
  | -- | Another process held the lock of 'openCache' for more than 5 seconds.
    CacheLocked
  | -- | 'sync' could not read an object of the store. The cache did not change.
    CacheStore StoreError
  | -- | A row of the cache is not what the cache wrote, for example an @id@
    -- that is not an 'Id'. The text says which row. Delete the cache and call
    -- 'sync' again.
    CorruptCache Text
  deriving (Eq, Show)

-- | The version of the schema. It is stored as @PRAGMA user_version@. Change
-- this number whenever a table changes. The next 'openCache' then deletes
-- the old file and starts again.
schemaVersion :: Int
schemaVersion = 4

-- | The path of the cache file for a store: @\<root\>/cache.sqlite@.
-- The root is the directory that 'Akyuu.Store.openStore' gets.
--
-- This function is pure: it does not look at the disk.
cachePath :: FilePath -> FilePath
cachePath root = root </> "cache.sqlite"

-- | Make the tables of the cache, and set the options of the connection.
--
-- The tables are @memories@, @edges@, @bodies@ and @about_refs@. The header of this module
-- shows their columns. Each @CREATE@ has @IF NOT EXISTS@, so it is safe to
-- call this function on a database that has them already.
--
-- The function also turns on WAL mode. 'openConn' sets the busy timeout
-- before this step.
--
-- The user version is the last step. After a crash in the middle, the version
-- is still 0, and the next 'openCache' throws the half-made file away.
createSchema :: Connection -> IO ()
createSchema c = do
  execute_ c "CREATE TABLE IF NOT EXISTS edges (src TEXT NOT NULL, kind TEXT NOT NULL, dst TEXT NOT NULL, PRIMARY KEY (src, kind, dst)) WITHOUT ROWID"
  execute_ c "CREATE TABLE IF NOT EXISTS memories (rowid INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, kind TEXT NOT NULL, created TEXT NOT NULL, agent TEXT NOT NULL)"
  execute_ c "CREATE VIRTUAL TABLE IF NOT EXISTS bodies USING fts5(body, tokenize = 'porter unicode61')"
  execute_ c "CREATE VIRTUAL TABLE IF NOT EXISTS bodies_vocab USING fts5vocab(bodies, 'row')"
  execute_ c "CREATE TABLE IF NOT EXISTS about_refs (src TEXT NOT NULL, ref TEXT NOT NULL, PRIMARY KEY (src, ref)) WITHOUT ROWID"
  execute_ c "PRAGMA journal_mode = WAL"
  execute_ c (Query $ T.pack ("PRAGMA user_version =" ++ show schemaVersion))

-- | Try to use the cache file that is already there.
--
-- Returns the open connection if the file is a database and its user version
-- is 'schemaVersion'. Returns 'Nothing' if the file does not exist, if it is
-- not a database ('ErrorNotADatabase' or 'ErrorCorrupt'), or if it has
-- another version.
--
-- Any other 'SQLError' goes up to the caller, for example 'ErrorBusy' or
-- 'ErrorLocked'. A busy file can be a good cache that another agent uses, so
-- 'openCache' must not delete it.
--
-- The function closes the connection in each case that returns 'Nothing', and
-- also if an error ends it. The caller closes the connection of a 'Just'.
tryExisting :: FilePath -> IO (Maybe Connection)
tryExisting path =
  either (const Nothing) id
    <$> tryJust
      notADatabase
      ( bracketOnError (openConn path) close $ \conn -> do
          [Only v] <- query_ conn "PRAGMA user_version" :: IO [Only Int]
          if v == schemaVersion
            then pure (Just conn)
            else close conn >> pure Nothing
      )
  where
    notADatabase e = guard (sqlError e `elem` [ErrorNotADatabase, ErrorCorrupt])

-- | Open a connection and set its busy timeout to 5 seconds. Then a call
-- waits for a lock of another agent, and does not fail at once with
-- @BUSY@.
--
-- The timeout belongs to the connection and is not saved in the file, so each
-- new connection must set it. It is the first step, so that also the read of
-- the user version waits.
openConn :: FilePath -> IO Connection
openConn path = do
  conn <- open path
  -- The cache holds the text of every memory. A store object is written with
  -- the mode 0600, but SQLite makes a new database (and its WAL side files)
  -- with the mode 0666 & ~umask. On every open, put the database back to the
  -- owner-only mode: that also repairs a cache that an older akyuu has left
  -- readable by the group and by others. If the file is not this user's to
  -- change, or the filesystem has no modes at all, the attempt is skipped.
  ignoreIO (setFileMode path 0o600)
  let configure = do
        execute_ conn "PRAGMA busy_timeout = 5000"
        execute_ conn "PRAGMA synchronous = NORMAL"
        execute_ conn "PRAGMA temp_store = MEMORY"
  configure `onException` close conn
  pure conn

-- | Open the cache of a store. Make the file and the tables if they are not
-- there.
--
-- If the file exists but is not a usable cache, delete it and make a new one.
-- That is the case if the file is not a database, or if its user version is
-- not 'schemaVersion'. The result is then an empty cache, and 'sync' fills it.
--
-- The function also turns on the options for many agents at once: WAL mode
-- and a busy timeout. See the notes in @docs/development-log.md@.
--
-- The whole call runs under a lock file, @cache.sqlite.lock@ (see
-- 'withOpenLock'). Two processes that find a bad file at the same time then
-- cannot delete the file that the other one made. The lock is released when
-- the call returns. It does not guard later use of the 'Cache'. SQLite has
-- its own locks for that.
--
-- Returns 'CacheIO' if the lock file cannot be made, for example if the
-- directory does not exist. Returns 'CacheLocked' if another process holds
-- the lock for more than 5 seconds. Returns 'CacheSQL' if SQLite gives an
-- error, also if the file is busy or locked after the timeout. The file then
-- stays.
openCache :: FilePath -> IO (Either CacheError Cache)
openCache root = withOpenLock root $ tryAs CacheSQL $ do
  let path = cachePath root
  conn <- maybe (fresh path) pure =<< tryExisting path
  ix <- Index conn <$> newIORef emptyCacheState <*> newMVar ()
  Cache (pure conn) ix <$> newIORef False
  where
    fresh path = do
      mapM_ (ignoreIO . removeFile) [path, path ++ "-wal", path ++ "-shm"]
      conn <- openConn path
      createSchema conn `onException` close conn
      pure conn

-- | Open one more connection to the database of a cache that is open, for the
-- queries of another thread. The two share one 'Index', so a memory that one
-- of them finds in the store is there for both, and the graph is in memory once.
--
-- Unlike 'openCache', this never replaces the file: the first cache uses it. If
-- the file is not the one that the first cache has, the result is an error.
--
-- 'sync' and the two graph queries run on the connection of the first cache.
-- Close that one last, and do not use it from a thread of its own while
-- siblings are in use: a sibling can be in a transaction on it.
openSibling :: FilePath -> Cache -> IO (Either CacheError Cache)
openSibling root cache = do
  r <- tryAs CacheSQL (tryExisting (cachePath root))
  case r of
    Left e -> pure (Left e)
    Right Nothing -> pure (Left (CorruptCache "The cache file changed while it was open."))
    Right (Just conn) -> Right . Cache (pure conn) (cacheIndex cache) <$> newIORef False

-- | A cache that uses the connection of whatever sibling the action gives, at
-- each query. A long call can then give its connection back while it waits, and
-- go on with another one. The first argument is any cache of the same family.
-- The result owns nothing, so do not close it.
viaCache :: Cache -> IO Cache -> Cache
viaCache family current = family {cacheConn = cacheConn =<< current}

-- | Run an action with the lock of 'openCache'.
--
-- The lock is an exclusive @flock@ on @cache.sqlite.lock@, next to the cache
-- file. The OS releases it when the holder ends, so a crash cannot leave it
-- held. The lock file stays on disk. This is normal.
--
-- Like the lock of "Akyuu.Refs", the function does not wait inside the lock
-- call, because a blocked call would also block the other Haskell threads of
-- the program. It tries the lock, and if it is taken, waits 10 ms with
-- 'threadDelay' and tries again, up to 500 times (about 5 seconds, like the
-- busy timeout). Then it returns 'CacheLocked'.
--
-- An 'IOException' from the lock, or from the action, becomes 'CacheIO'.
withOpenLock :: FilePath -> IO (Either CacheError a) -> IO (Either CacheError a)
withOpenLock root act = go (500 :: Int)
  where
    lock = cachePath root ++ ".lock"
    go 0 = pure (Left CacheLocked) -- tried 500 times: give up
    go k = do
      got <- tryAs CacheIO (withTryFileLock lock Exclusive (const act))
      case got of
        Left e -> pure (Left e)
        Right Nothing -> threadDelay 10000 >> go (k - 1)
        Right (Just v) -> pure v

-- | Close the cache, unless 'detachCache' was called because an in-flight
-- operation outlasted the shutdown deadline. Do not use the 'Cache' after
-- this call.
closeCache :: Cache -> IO ()
closeCache cache = do
  skip <- readIORef (cacheSkipClose cache)
  unless skip (close =<< cacheConn cache)

-- | Mark the cache so 'closeCache' becomes a no-op. Used only when process
-- shutdown times out waiting for a long-running handler, so SQLite is not
-- closed under a live call right before the process exits.
detachCache :: Cache -> IO ()
detachCache cache = writeIORef (cacheSkipClose cache) True

-- | Read SQLite's per-connection @PRAGMA data_version@. It changes whenever
-- another connection commits to the database file.
queryDataVersion :: Connection -> IO (Either CacheError Int)
queryDataVersion c = do
  r <- tryAs CacheSQL (query_ c "PRAGMA data_version" :: IO [Only Int])
  pure $ case r of
    Left e -> Left e
    Right [Only v] -> Right v
    Right _ -> Left (CorruptCache "PRAGMA data_version")

-- | Check @PRAGMA data_version@ and invalidate memoised SQLite views if
-- another connection committed since the last check.
refreshDataVersion :: Index -> IO (Either CacheError (Bool, CacheState))
refreshDataVersion ix = do
  dvRes <- queryDataVersion (ixConn ix)
  case dvRes of
    Left e -> pure (Left e)
    Right dv -> do
      st0 <- readIORef (ixState ix)
      if csDataVersion st0 == Just dv
        then pure (Right (False, st0))
        else do
          let st1 =
                st0
                  { csGen = csGen st0 + 1,
                    csDataVersion = Just dv,
                    csCachedIds = Nothing,
                    csGraph = Nothing,
                    csAboutRefs = Nothing
                  }
          writeIORef (ixState ix) st1
          pure (Right (True, st1))

-- | Clear memoised SQLite views before a write transaction so an async
-- exception between SQLite commit and post-write state update can never leave
-- stale memos behind.
invalidateMemos :: Index -> IO ()
invalidateMemos ix =
  atomicModifyIORef' (ixState ix) $ \st ->
    ( st
        { csGen = csGen st + 1,
          csCachedIds = Nothing,
          csGraph = Nothing,
          csAboutRefs = Nothing
        },
      ()
    )

-- | Add a memory to the cache: its row, its edges and its body.
--
-- The 'Id' is the name of the object in the store. 'sync' passes the name that
-- it read from the file, and not a new hash of the content.
--
-- If the 'Id' is already in the cache, the function does nothing. An object
-- never changes, so there is nothing to update. It is one transaction.
index :: Cache -> Id -> Memory -> IO (Either CacheError ())
index cache i m = withIndex cache $ \ix -> do
  prevCached <- csCachedIds <$> readIORef (ixState ix)
  invalidateMemos ix
  r <- tryAs CacheSQL $ withImmediateTransaction (ixConn ix) $ insertMemory (ixConn ix) i m
  case r of
    Left e -> pure (Left e)
    Right () -> do
      let !nextCached = Set.insert i <$> prevCached
      atomicModifyIORef' (ixState ix) $ \st ->
        (st {csCachedIds = nextCached, csIndexed = True}, ())
      pure (Right ())

-- | Write the rows of a memory: the @memories@ row, one @edges@ row for each
-- edge, the @bodies@ row, and one @about_refs@ row for each about-ref link. If the 'Id' is already in
-- @memories@, write nothing.
--
-- This function does not start a transaction. 'index' and 'sync' put it in
-- one, so that several memories can share one transaction.
insertMemory :: Connection -> Id -> Memory -> IO ()
insertMemory c i m = do
  let iText = render i
  present <- query c "SELECT 1 FROM memories WHERE id = ?" (Only iText) :: IO [Only Int]
  when (null present) $ do
    execute
      c
      "INSERT INTO memories (id, kind, created, agent) VALUES (?,?,?,?)"
      (iText, memKind m, memCreated m, memAgent m)
    -- The body goes in the row with the same rowid as the @memories@ row.
    rowid <- lastInsertRowId c
    forM_ (Set.toList (memEdges m)) $ \e ->
      execute
        c
        "INSERT INTO edges (src, kind, dst) VALUES (?,?,?)"
        (iText, edgeToHeader (kind e), render (target e))
    execute c "INSERT INTO bodies (rowid, body) VALUES (?,?)" (rowid, indexedBody (memBody m))
    forM_ (Set.toList (memAboutRefs m)) $ \r ->
      execute c "INSERT INTO about_refs (src, ref) VALUES (?,?)" (iText, nameText r)

-- | The text that goes in the full-text index: the body, with U+FFFD in place
-- of the two characters that mark a snippet. Then a mark in a snippet always
-- comes from 'search', and never from the body. The index is only for the
-- search, so the loss is small: both characters are control characters.
indexedBody :: Text -> Text
indexedBody = T.map (\c -> if c == snippetOpen || c == snippetClose then '\xFFFD' else c)

-- | Delete the rows of a memory: its body, the edges and the about-ref links
-- that start at it, and its @memories@ row.
--
-- The order matters. The body is found through the @memories@ row, so that
-- row goes last. Edges of other memories that point to this 'Id' stay. If the
-- 'Id' is not in the cache, the function deletes nothing.
--
-- This function does not start a transaction. 'forget' and 'sync' put it in
-- one.
deleteMemory :: Connection -> Id -> IO ()
deleteMemory c i = do
  execute c "DELETE FROM bodies WHERE rowid = (SELECT rowid FROM memories WHERE id = ?)" (i')
  execute c "DELETE FROM edges WHERE src = ?" (i')
  execute c "DELETE FROM about_refs WHERE src = ?" (i')
  execute c "DELETE FROM memories WHERE id = ?" (i')
  where
    i' = Only $ render i

-- | Remove a memory from the cache: its row, the edges that start at it and
-- its body.
--
-- Edges of other memories that point /to/ this 'Id' stay. They are dangling
-- targets now, and the graph allows that. If the 'Id' is not in the cache,
-- the function does nothing. It is one transaction.
forget :: Cache -> Id -> IO (Either CacheError ())
forget cache i = withIndex cache $ \ix -> do
  invalidateMemos ix
  r <- tryAs CacheSQL $ withImmediateTransaction (ixConn ix) $ deleteMemory (ixConn ix) i
  case r of
    Left e -> pure (Left e)
    Right () -> do
      atomicModifyIORef' (ixState ix) $ \st ->
        (st {csSynced = False}, ())
      pure (Right ())

-- | The 'Id' of every memory in the cache.
cachedIds :: Cache -> IO (Either CacheError (Set Id))
cachedIds cache = cachedIdsOn =<< cacheConn cache

cachedIdsOn :: Connection -> IO (Either CacheError (Set Id))
cachedIdsOn c = do
  rows <- tryAs CacheSQL (query_ c "SELECT id FROM memories" :: IO [Only Text])
  pure (rows >>= fmap Set.fromList . traverse (parseCached . fromOnly))

-- | What 'sync' changed. The order of each list is not defined.
data SyncReport = SyncReport
  { -- | The memories that the store had and the cache did not.
    added :: [Id],
    -- | The memories that the cache had and the store did not.
    removed :: [Id]
  }
  deriving (Eq, Show)

-- | Compare what the store has with what the cache has. This function is pure.
--
-- @diff want have@ puts in 'added' each 'Id' that is in @want@ and not in
-- @have@. It puts in 'removed' each 'Id' that is in @have@ and not in @want@.
-- No 'Id' is in both lists.
diff :: Set Id -> Set Id -> SyncReport
diff tgt cur =
  SyncReport
    { added = Set.toList x,
      removed = Set.toList y
    }
  where
    x = tgt `Set.difference` cur
    y = cur `Set.difference` tgt

-- | Make the cache match the store.
--
-- One call at a time runs for a cache and its siblings ('Index'); a call that
-- waited then finds little to do.
--
-- On repeated calls on the same open 'Cache', tracks per-shard directory
-- modification times and SQLite's @PRAGMA data_version@ so an up-to-date cache
-- only stats shard directories instead of listing all 256 shards and scanning
-- @memories@. Shards whose mtime is within 2 seconds of now are re-listed to
-- guard against coarse filesystem timestamp ticks, and shards that previously
-- had skipped @BadMemory@ or @NotFound@ entries are always retried.
sync :: Cache -> Store -> IO (Either CacheError SyncReport)
sync cache st = withIndex cache $ \ix -> runExceptT $ do
  (dvChanged, st0) <- ExceptT (refreshDataVersion ix)
  now <- liftIO getPOSIXTime
  let base = Store.storeRoot st </> "store"
  entries <- withExceptT (CacheStore . StoreIO) (ExceptT (tryAs id (listDirectory base)))
  let shardNames = filter Store.isShardName entries
  (shards1, recent1, anyIdChanged) <- scanShards base now st0 shardNames
  let presentSet = Set.fromList (Map.keys shards1)
      vanished = not (Set.null (Map.keysSet (csShards st0) `Set.difference` presentSet))
      needDiff =
        not (csSynced st0)
          || dvChanged
          || isNothing (csCachedIds st0)
          || anyIdChanged
          || vanished
          || csIndexed st0
          || not (Set.null (csRetryShards st0))
  if not needDiff
    then do
      liftIO $
        writeIORef
          (ixState ix)
          st0
            { csShards = shards1,
              csRecentShards = recent1
            }
      pure SyncReport {added = [], removed = []}
    else do
      have <- case csCachedIds st0 of
        Just s | not dvChanged -> pure s
        _ -> ExceptT (cachedIdsOn (ixConn ix))
      let storeIds = Set.unions (Map.elems (Map.map snd shards1))
          report = diff storeIds have
      (new, skippedShards) <-
        if null (added report)
          then pure ([], Set.empty)
          else fetchAllWithSkips st (added report)
      let didWrite = not (null new) || not (null (removed report))
      when didWrite $ do
        liftIO (invalidateMemos ix)
        ExceptT $
          tryAs CacheSQL $
            withImmediateTransaction (ixConn ix) $ do
              forM_ new $ \(i, m) -> insertMemory (ixConn ix) i m
              forM_ (removed report) (deleteMemory (ixConn ix))
      let !have1 =
            (have `Set.union` Set.fromList (map fst new))
              `Set.difference` Set.fromList (removed report)
          st1 =
            st0
              { csGen = if didWrite then csGen st0 + 1 else csGen st0,
                csSynced = True,
                csShards = shards1,
                csRecentShards = recent1,
                csRetryShards = skippedShards,
                csIndexed = False,
                csCachedIds = Just have1,
                csGraph = if didWrite then Nothing else csGraph st0,
                csAboutRefs = if didWrite then Nothing else csAboutRefs st0
              }
      liftIO (writeIORef (ixState ix) st1)
      pure report {added = map fst new}
  where
    -- Window (in seconds) within which a shard's mtime is treated as
    -- potentially sharing a filesystem tick with a concurrent external write.
    recentTickWindow :: POSIXTime
    recentTickWindow = 2

    scanShards :: FilePath -> POSIXTime -> CacheState -> [FilePath] -> ExceptT CacheError IO (Map FilePath (POSIXTime, Set Id), Set FilePath, Bool)
    scanShards base now st0 names = go Map.empty Set.empty False names
      where
        go !acc !recent !changed [] = pure (acc, recent, changed)
        go !acc !recent !changed (d : ds) = do
          mStatus <-
            withExceptT (CacheStore . StoreIO) . ExceptT $
              tryAs id (tryJust (guard . isDoesNotExistError) (getFileStatus (base </> d)))
          case mStatus of
            Left () -> go acc recent changed ds
            Right status
              | not (isDirectory status) -> go acc recent changed ds
              | otherwise -> do
                  let mtime = modificationTimeHiRes status
                      isRecent = now - mtime < recentTickWindow
                      recent' = if isRecent then Set.insert d recent else recent
                      cached = Map.lookup d (csShards st0)
                      mustList =
                        not (csSynced st0)
                          || isRecent
                          || d `Set.member` csRecentShards st0
                          || d `Set.member` csRetryShards st0
                          || case cached of
                            Nothing -> True
                            Just (prevMtime, _) -> prevMtime /= mtime
                  if not mustList
                    then case cached of
                      Just entry -> go (Map.insert d entry acc) recent' changed ds
                      Nothing -> go acc recent' changed ds
                    else do
                      ids <- withExceptT CacheStore (ExceptT (Store.listShard st d))
                      let idSet = Set.fromList ids
                          shardChanged = case cached of
                            Nothing -> not (Set.null idSet)
                            Just (_, prevIds) -> prevIds /= idSet
                      go (Map.insert d (mtime, idSet) acc) recent' (changed || shardChanged) ds

-- | Read these objects from the store, returning both the loaded memories and
-- the set of shard names that had skipped @NotFound@ or @BadMemory@ entries
-- (so the next 'sync' retries them even if the shard mtime has not changed).
fetchAllWithSkips :: Store -> [Id] -> ExceptT CacheError IO ([(Id, Memory)], Set FilePath)
fetchAllWithSkips st ids = do
  results <- withExceptT CacheStore $ traverse (ExceptT . fetch) ids
  let loaded = [(i, m) | Right (i, m) <- results]
      skipped = Set.fromList [Store.shardName i | Left i <- results]
  pure (loaded, skipped)
  where
    fetch i = do
      r <- Store.get st i
      pure $ case r of
        Left (NotFound _) -> Right (Left i)
        Left (BadMemory _ _) -> Right (Left i)
        Left e -> Left e
        Right m -> Right (Right (i, m))

-- | Read these objects from the store. An object that is not there any more
-- (GC swept it) is left out of the result, and so is a file that is not a valid
-- memory (for example one that a person edited by hand): one bad file must not
-- stop every search. 'Akyuu.Ops.verifyStore' reports such a file, and the next
-- sync tries it again. Every other store error (the disk) becomes 'CacheStore'.
fetchAll :: Store -> [Id] -> ExceptT CacheError IO [(Id, Memory)]
fetchAll st ids = fst <$> fetchAllWithSkips st ids

-- | Delete every row of the four tables. The tables stay.
--
-- This function does not start a transaction. 'reindex' puts it in the same
-- one as the new rows.
clearAll :: Connection -> IO ()
clearAll c = do
  execute_ c "DELETE FROM bodies;"
  execute_ c "DELETE FROM edges;"
  execute_ c "DELETE FROM about_refs;"
  execute_ c "DELETE FROM memories;"

-- | Throw away everything in the cache, and read the whole store again. Use
-- it if the cache might be wrong, for example after a change in the code that
-- reads memories. The report lists every memory of the store in 'added'.
--
-- The function reads every object first. Then it clears the tables and
-- writes the new rows in one transaction. If the store cannot be read, or the
-- write fails, the cache does not change.
reindex :: Cache -> Store -> IO (Either CacheError SyncReport)
reindex cache s = withIndex cache $ \ix -> runExceptT $ do
  ids <- withExceptT CacheStore (ExceptT (Store.list s))
  new <- fetchAll s ids
  let c = ixConn ix
  liftIO $
    atomicModifyIORef' (ixState ix) $ \st ->
      ( emptyCacheState {csGen = csGen st + 1},
        ()
      )
  ExceptT $ tryAs CacheSQL $ withImmediateTransaction c $ do
    clearAll c
    forM_ new $ \(i, m) -> insertMemory c i m
  pure SyncReport {added = map fst new, removed = []}

-- | Read an 'Id' from the text of a row. Returns 'CorruptCache', with the text,
-- if the text is not an 'Id': the cache wrote something else.
parseCached :: Text -> Either CacheError Id
parseCached t = first (const (CorruptCache t)) (parse t)

-- | Read the @kind@ column of an @edges@ row. The names are the header names of
-- the file format, from 'edgeToHeader', so the writer and the reader cannot
-- differ. Returns 'CorruptCache' for a name that no kind has.
parseKind :: Text -> Either CacheError EdgeType
parseKind t =
  maybe (Left (CorruptCache t)) Right $
    lookup t [(edgeToHeader k, k) | k <- [minBound .. maxBound]]

-- | Read one @edges@ row: the @(src, kind, dst)@ texts become the 'Id' of the
-- source memory and an 'Edge'. Returns 'CorruptCache' for the first part that
-- does not parse.
parseEdge :: (Text, Text, Text) -> Either CacheError (Id, Edge)
parseEdge (s, k, d) = do
  src <- parseCached s
  ek <- parseKind k
  dst <- parseCached d
  pure (src, Edge ek dst)

-- | Make the graph from the rows of the two tables: the @id@ of each
-- @memories@ row, and the @(src, kind, dst)@ of each @edges@ row. This function
-- is pure.
--
-- Each memory is a node of the graph, also if it has no edges. Each edge row
-- is a graph of one edge, and '<>' joins them. A 'Graph' is a 'Monoid', so
-- the order of the rows does not matter. Returns 'CorruptCache' for the first
-- row that does not parse.
build :: ([Only Text], [(Text, Text, Text)]) -> Either CacheError Graph
build (ms, es) = do
  ids <- traverse (parseCached . fromOnly) ms
  edges <- traverse parseEdge es
  pure $
    foldMap (\i -> Graph.singleton i []) ids
      <> foldMap (\(s, e) -> Graph.singleton s [e]) edges

-- | The graph of all the memories in the cache.
--
-- It must equal @foldMap memoryGraph@ over the same memories. Build it the
-- same way: one 'Akyuu.Graph.singleton' for each @memories@ row, with the
-- edges of that row, joined with '<>'. An empty cache gives 'mempty'.
loadGraph :: Cache -> IO (Either CacheError Graph)
loadGraph cache = withIndex cache $ \ix -> do
  refreshed <- refreshDataVersion ix
  case refreshed of
    Left e -> pure (Left e)
    Right (_, st) -> case csGraph st of
      Just (gGen, g) | gGen == csGen st -> pure (Right g)
      _ -> do
        let c = ixConn ix
        rows <-
          tryAs CacheSQL $
            withTransaction c $
              (,)
                <$> query_ c "SELECT id FROM memories"
                <*> query_ c "SELECT src, kind, dst FROM edges"
        case rows >>= build of
          Left e -> pure (Left e)
          Right g -> do
            writeIORef (ixState ix) st {csGraph = Just (csGen st, g)}
            pure (Right g)

-- | The about-ref links of every memory in the cache. A memory with no links
-- has no entry. A row with a ref name that is not valid is left out: the
-- store, not the cache, is the truth.
loadAboutRefs :: Cache -> IO (Either CacheError (Map Id (Set Name)))
loadAboutRefs cache = withIndex cache $ \ix -> do
  refreshed <- refreshDataVersion ix
  case refreshed of
    Left e -> pure (Left e)
    Right (_, st) -> case csAboutRefs st of
      Just (aGen, m) | aGen == csGen st -> pure (Right m)
      _ -> do
        rows <- tryAs CacheSQL (query_ (ixConn ix) "SELECT src, ref FROM about_refs" :: IO [(Text, Text)])
        case fmap
          ( \rs ->
              Map.fromListWith
                (<>)
                [(i, Set.singleton n) | (s, r) <- rs, Right i <- [parse s], Right n <- [mkName r]]
          )
          rows of
          Left e -> pure (Left e)
          Right m -> do
            writeIORef (ixState ix) st {csAboutRefs = Just (csGen st, m)}
            pure (Right m)

-- | A short view of one memory: the headers without the edges, and the
-- first line of the body. A list of these is enough to draw a graph of the
-- store, without a read of every whole body.
data Summary = Summary
  { sumId :: Id,
    sumKind :: Text,
    sumAgent :: Text,
    sumCreated :: UTCTime,
    -- | The first line of the body, cut by 'firstLine'.
    sumFirstLine :: Text
  }
  deriving (Eq, Show)

-- | The first line of a body, for a list. This function is pure.
--
-- It looks only at the first 400 characters, like the query of
-- 'summaries'. Leading blank lines are skipped, the line loses the white
-- space at its ends, and it keeps at most 120 characters. A NUL ends the
-- line: SQLite ends the text of a column at a NUL, so 'summaries' and this
-- function then give the same result.
firstLine :: Text -> Text
firstLine =
  T.take 120
    . T.strip
    . T.takeWhile (`notElem` ['\n', '\0'])
    . T.dropWhile (`elem` ['\n', '\r', ' ', '\t'])
    . T.take 400

-- | A 'Summary' of every memory in the cache, sorted by 'Id'.
--
-- The rows come from the @memories@ table and the start of each body in the
-- @bodies@ table. The query reads only the first 400 characters of a body,
-- so a big body costs no more than a small one. It is one read transaction,
-- and it writes nothing.
--
-- Returns 'CorruptCache' for a row with an @id@ that is not an 'Id'.
summaries :: Cache -> IO (Either CacheError [Summary])
summaries cache = do
  c <- cacheConn cache
  rows <-
    tryAs CacheSQL $
      withTransaction c $
        query_
          c
          "SELECT memories.id, memories.kind, memories.agent, memories.created, \
          \substr(bodies.body, 1, 400) \
          \FROM memories JOIN bodies ON bodies.rowid = memories.rowid \
          \ORDER BY memories.id"
  pure (rows >>= traverse toSummary)

-- | A 'Summary' for each of the given 'Id's that is present in the cache.
summariesFor :: Cache -> [Id] -> IO (Either CacheError (Map Id Summary))
summariesFor _ [] = pure (Right Map.empty)
summariesFor cache is = do
  c <- cacheConn cache
  rows <-
    tryAs CacheSQL $
      withTransaction c $
        concat <$> traverse (queryBatch c) (chunksOf 500 is)
  pure (rows >>= fmap (Map.fromList . map (\s -> (sumId s, s))) . traverse toSummary)
  where
    queryBatch c batch =
      query
        c
        ( Query
            ( "SELECT memories.id, memories.kind, memories.agent, memories.created, \
              \substr(bodies.body, 1, 400) \
              \FROM memories JOIN bodies ON bodies.rowid = memories.rowid \
              \WHERE memories.id IN ("
                <> T.intercalate "," (map (const "?") batch)
                <> ")"
            )
        )
        (map render batch) ::
        IO [(Text, Text, Text, UTCTime, Text)]

toSummary :: (Text, Text, Text, UTCTime, Text) -> Either CacheError Summary
toSummary (i, k, a, t, b) = (\x -> Summary x k a t (firstLine b)) <$> parseCached i

chunksOf :: Int -> [a] -> [[a]]
chunksOf _ [] = []
chunksOf n xs = let (a, b) = splitAt n xs in a : chunksOf n b

-- | A memory that matched a search.
data Hit = Hit
  { -- | The memory.
    hitId :: Id,
    -- | A short piece of the body around the match. Each matching word is
    -- between 'snippetOpen' and 'snippetClose'. The body does not hold these
    -- two characters (the index has U+FFFD in their place), so no text of the
    -- body can look like a mark. Show a snippet with 'Akyuu.Render.snippetText'.
    hitSnippet :: Text
  }
  deriving (Eq, Show)

-- | The character before a matching word in a snippet: @\\x01@. It cannot be
-- in the text of a snippet, see 'indexedBody'.
snippetOpen :: Char
snippetOpen = '\x01'

-- | The character after a matching word in a snippet: @\\x02@.
snippetClose :: Char
snippetClose = '\x02'

-- | Search the bodies of the memories.
--
-- The text is a list of words, not an FTS5 query: 'ftsQuery' makes the query
-- from it, so no input can be a syntax error. A memory matches if its body
-- has all the words. The match ignores case, and it matches word stems
-- ("derive" finds "derived"). The best match is first, by @bm25@.
--
-- The number is the most hits to return. A number of 0 or less gives no hits.
-- A text without words gives no hits.
search :: Cache -> Text -> Int -> IO (Either CacheError [Hit])
search c q n = runFts c (ftsQuery q) n

-- | Run a query of FTS5 and return the hits, best first. The text must be a
-- valid FTS5 query: 'ftsQuery' or 'searchFuzzy' make it.
runFts :: Cache -> Text -> Int -> IO (Either CacheError [Hit])
runFts cache fq n
  | n <= 0 || T.null fq = pure (Right [])
  | otherwise = do
      c <- cacheConn cache
      rows <- tryAs CacheSQL (query c theQuery (fq, n) :: IO [(Text, Text)])
      pure (rows >>= traverse (\(t, s) -> (\i -> Hit i s) <$> parseCached t))
  where
    theQuery =
      "SELECT memories.id, snippet(bodies, 0, char(1), char(2), '...', 10) \
      \FROM bodies JOIN memories ON memories.rowid = bodies.rowid \
      \WHERE bodies MATCH ? \
      \ORDER BY bm25(bodies) \
      \LIMIT ?"

-- | The time of creation of some memories. An 'Id' that is not in the cache
-- has no entry.
createdTimes :: Cache -> [Id] -> IO (Either CacheError (Map Id UTCTime))
createdTimes _ [] = pure (Right Map.empty)
createdTimes cache is = do
  c <- cacheConn cache
  rows <-
    tryAs CacheSQL $
      withTransaction c $
        concat <$> traverse (queryBatch c) (chunksOf 500 is)
  pure (rows >>= fmap Map.fromList . traverse (\(i, t) -> (\x -> (x, t)) <$> parseCached i))
  where
    queryBatch c batch =
      query
        c
        (Query ("SELECT id, created FROM memories WHERE id IN (" <> T.intercalate "," (map (const "?") batch) <> ")"))
        (map render batch) ::
        IO [(Text, UTCTime)]

-- | What 'searchFuzzy' did to a word that the index does not have.
data Correction
  = -- | The word is the start of a term: it was searched as a prefix.
    PrefixOf Text
  | -- | The word is near some terms (a typing mistake): it was searched as
    -- any of these terms. The terms are stems, because the index holds stems.
    SpelledAs Text [Text]
  | -- | This many hits were added, or moved up, because their meaning is
    -- near the query ('Akyuu.Embed'). The count is of the memories that the
    -- text index did not return.
    AddedByMeaning Int
  | -- | The search by meaning was set but did not run. The text says why.
    MeaningUnavailable Text
  deriving (Eq, Show)

-- | 'search' that forgives a word that the index does not have.
--
-- Exact hits come first. When room remains, pure alphanumeric words of at
-- least two characters may add prefix-only hits. For each word:
--
-- 1. If the word exists, search it exactly. Add longer terms only after exact
--    hits, and only when the result has room.
-- 2. If the word does not exist but starts a term, search it as a prefix.
-- 3. Else, if some terms are within a few edits ('Akyuu.Fuzzy.nearTerms'),
--    it is any of them.
-- 4. Else it is searched as it is, and the memory does not match.
--
-- The second part of the result lists each change, so a caller can show it.
-- The memory must still hold all the words (or the words that stand for
-- them): the match is not wider than 'search' for words that exist.
searchFuzzy :: Cache -> Text -> Int -> IO (Either CacheError ([Hit], [Correction]))
searchFuzzy cache q n
  | n <= 0 || null ws = pure (Right ([], []))
  | otherwise = do
      vocabRef <- newIORef Nothing
      c <- cacheConn cache
      runExceptT $ do
        planned <- traverse (ExceptT . plan c vocabRef) ws
        -- A group in parentheses needs an explicit AND: the space between two
        -- phrases is an AND, but between a group and a phrase it is a syntax error.
        exactHits <- ExceptT (runFts cache (T.intercalate " AND " [term | (term, _, _) <- planned]) n)
        let notes = concat [note | (_, note, _) <- planned]
            expanded = [fromMaybe base more | (base, _, more) <- planned]
        hits <-
          if length exactHits >= n || all isNothing [more | (_, _, more) <- planned]
            then pure exactHits
            else do
              widened <- ExceptT (runFts cache (T.intercalate " AND " expanded) n)
              let exactIds = Set.fromList (map hitId exactHits)
                  extra = take (n - length exactHits) [h | h <- widened, hitId h `Set.notMember` exactIds]
              pure (exactHits <> extra)
        pure (hits, notes)
  where
    ws = T.words (T.map (\ch -> if ch == '\0' then ' ' else ch) q)
    quote w = "\"" <> T.replace "\"" "\"\"" w <> "\""
    has c fq = do
      rows <- tryAs CacheSQL (query c "SELECT 1 FROM bodies WHERE bodies MATCH ? LIMIT 1" (Only fq) :: IO [Only Int])
      pure (not . null <$> rows)
    loadVocab c vocabRef = do
      cached <- readIORef vocabRef
      case cached of
        Just v -> pure (Right v)
        Nothing -> do
          r <- tryAs CacheSQL (query_ c "SELECT term, doc FROM bodies_vocab" :: IO [(Text, Int)])
          case r of
            Left e -> pure (Left e)
            Right v -> writeIORef vocabRef (Just v) >> pure (Right v)
    plan c vocabRef w = do
      exact <- has c (quote w)
      case exact of
        Left e -> pure (Left e)
        Right hasExact
          | hasExact -> do
              pre <- if widenable w then has c (quote w <> "*") else pure (Right False)
              pure $ case pre of
                Left e -> Left e
                Right True -> Right (quote w, [], Just ("(" <> quote w <> " OR " <> quote w <> "*)"))
                Right False -> Right (quote w, [], Nothing)
          | otherwise -> do
              pre <- if widenable w then has c (quote w <> "*") else pure (Right False)
              case pre of
                Left e -> pure (Left e)
                Right True -> pure (Right (quote w <> "*", [PrefixOf w], Nothing))
                Right False -> do
                  vocab <- loadVocab c vocabRef
                  pure $ case vocab of
                    Left e -> Left e
                    Right v -> case Fuzzy.nearTerms 4 (T.toLower w) v of
                      [] -> Right (quote w, [], Nothing)
                      ts -> Right ("(" <> T.intercalate " OR " (map quote ts) <> ")", [SpelledAs w ts], Nothing)
    widenable w = T.length w >= 2 && T.all isAlphaNum w
