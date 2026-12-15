-- | Experimental checkpoint storage, separate from the live v1 store. Only
-- CURRENT publishes state. Immutable preparations never count as accepted data.
module Akyuu.Sync.Repository
  ( Repository,
    Snapshot,
    Pack,
    RepositoryError (..),
    WriteTarget (..),
    Boundary (..),
    FaultHook,
    initialise,
    initialiseWith,
    openRepository,
    openSnapshot,
    readStoreIdentity,
    loadSnapshot,
    loadSnapshotWithPack,
    verifyRepository,
    commitLocal,
    commitLocalFrom,
    commitLocalChecked,
    commitLocalCheckedFrom,
    commitLocalWith,
    importState,
    importStateWith,
    snapshotId,
    snapshotState,
    snapshotCheckpoint,
    readMemory,
    readMemoryBytes,
    archiveSnapshot,
    archiveSnapshotWith,
    acknowledgePublished,
    acknowledgePublishedWith,
    CollectionPlan (..),
    planCollection,
    collect,
    collectWith,
    maxPayloadBytes,
    verifyIncoming,
    archiveIncoming,
  )
where

import Akyuu.Fs (AtomicStep (Renamed), atomicWriteWith, hGetBounded, ifMissing, ignoreIO, syncDir, tryWith)
import Akyuu.Graph (Edge (kind, target), EdgeType (Follows), retains)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.Memory (Memory (memEdges), MemoryParseError, parseMemory)
import Akyuu.Mutation (withMutation)
import Akyuu.Sync.Checkpoint (Checkpoint, CheckpointError, CheckpointId (CheckpointId), activeObjects, checkpointEvents, checkpointId, checkpointObjects, checkpointStore, evictedObjects, maxCheckpointBytes, mkCheckpoint, parseCheckpoint, pendingEvents, pendingObjects, renderCheckpoint, withEvicted)
import Akyuu.Sync.Event (Event, maxEventBytes, renderEvent)
import Akyuu.Sync.Event qualified as Event
import Akyuu.Sync.Retention (actionPayloads, generationDistances, retained)
import Akyuu.Sync.State (State, StateError (StaleDependency), Version)
import Akyuu.Sync.State qualified as State
import Akyuu.Sync.Types (Action (AppendLog), EventId (EventId), Resource (RefResource), StoreId (StoreId), parseIdentifier, renderIdentifier, resourceOf)
import Control.Exception (IOException)
import Control.Monad (forM_, join, unless, when)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (ExceptT), runExceptT, throwE)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Foldable (traverse_)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8', encodeUtf8)
import System.Directory (canonicalizePath, createDirectory, doesDirectoryExist, listDirectory, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.IO (IOMode (ReadMode), hFileSize, withBinaryFile)
import System.IO.Error (isAlreadyExistsError)

data Repository = Repository FilePath StoreId deriving (Eq, Show)

data Snapshot = Snapshot FilePath Checkpoint State deriving (Eq, Show)

snapshotRoot :: Snapshot -> FilePath
snapshotRoot (Snapshot root _ _) = root

snapshotCheckpoint :: Snapshot -> Checkpoint
snapshotCheckpoint (Snapshot _ checkpoint _) = checkpoint

snapshotState :: Snapshot -> State
snapshotState (Snapshot _ _ state) = state

data RepositoryError
  = RepositoryIO IOException
  | RepositoryBusy
  | NotRepository
  | IdentityMismatch
  | InvalidPointer
  | MissingCurrent
  | MissingCheckpoint CheckpointId
  | InvalidCheckpoint CheckpointError
  | InvalidState StateError
  | CorruptData FilePath
  | OversizedData FilePath
  | InvalidMemory Id MemoryParseError
  | MissingPayload Id
  | MissingRetainedTarget Id Id
  | UnacceptedObject Id
  | MissingLogPredecessor EventId Id
  | StaleCheckpoint
  | InvalidRetentionDepth
  | ArchiveNotAccepted
  | CollectionIncomplete CheckpointId IOException
  | InvalidResidency
  | PublicationUncertain CheckpointId IOException
  deriving (Eq, Show)

data WriteTarget
  = IdentityFile
  | MemoryFile Id
  | EventFile EventId
  | CheckpointFile CheckpointId
  | CurrentFile
  | ArchiveMemoryFile Id
  | ArchiveEventFile EventId
  | ArchiveCheckpointFile CheckpointId
  deriving (Eq, Show)

data Boundary
  = DirectoryCreated FilePath
  | SnapshotValidated CheckpointId
  | WriteBoundary WriteTarget AtomicStep
  | MemoryEvicted Id
  | EvictionsSynced
  deriving (Eq, Show)

type FaultHook = Boundary -> IO ()

maxPayloadBytes :: Int
maxPayloadBytes = 16 * 1024 * 1024

-- | The largest generation depth that a collection accepts.
maxRetentionDepth :: Int
maxRetentionDepth = 1000

snapshotId :: Snapshot -> CheckpointId
snapshotId = checkpointId . snapshotCheckpoint

initialise :: FilePath -> StoreId -> IO (Either RepositoryError Repository)
initialise = initialiseWith (const (pure ()))

-- | Initialisation can resume after interruption, but never adopts a nonempty
-- legacy directory or changes an existing repository's identity.
initialiseWith :: FaultHook -> FilePath -> StoreId -> IO (Either RepositoryError Repository)
initialiseWith hook path store = fmap join $ tryWith RepositoryIO $ do
  ensureDirectory hook path
  root <- canonicalizePath path
  let repo = Repository root store
  withMutation root RepositoryBusy RepositoryIO $ \_ -> runExceptT $ do
    identity <- liftIO (ifMissing Nothing (Just <$> boundedRead 256 (root </> "IDENTITY")))
    case identity of
      Nothing -> do
        entries <- liftIO (listDirectory root)
        unless (all (\entry -> entry `elem` ["store.lock", "sync.lock"] || ".tmp" `T.isPrefixOf` T.pack entry) entries) (throwE NotRepository)
        liftIO (atomicWriteWith (hook . WriteBoundary IdentityFile) (root </> "IDENTITY") (identityBytes store))
      Just bytes -> unless (bytes == identityBytes store) (throwE IdentityMismatch)
    liftIO (traverse_ (ensureDirectory hook . (root </>)) ["events", "objects", "checkpoints"])
    current <- liftIO (ifMissing Nothing (Just <$> boundedRead 128 (root </> "CURRENT")))
    case current of
      Just _ -> ExceptT (loadSnapshot repo) >> pure repo
      Nothing -> do
        checkpoint <- either (throwE . InvalidCheckpoint) pure (mkCheckpoint store Set.empty Set.empty Set.empty Set.empty)
        let CheckpointId initialId = checkpointId checkpoint
            isTemporary = T.isPrefixOf ".tmp" . T.pack
        objectFiles <- liftIO (listDirectory (root </> "objects"))
        eventFiles <- liftIO (listDirectory (root </> "events"))
        checkpointFiles <- liftIO (listDirectory (root </> "checkpoints"))
        -- Empty initialisation can resume. A missing pointer in a repository
        -- with transaction data is corruption, not permission to reset it.
        unless
          ( all isTemporary (objectFiles <> eventFiles)
              && all (\file -> isTemporary file || file == T.unpack (Id.render initialId)) checkpointFiles
          )
          (throwE MissingCurrent)
        saveCheckpoint hook repo checkpoint
        publishCurrent hook repo checkpoint
        pruneCheckpoints repo [checkpointId checkpoint]
        pure repo

openRepository :: FilePath -> IO (Either RepositoryError Repository)
openRepository = fmap (fmap fst) . openSnapshot

-- | Open a repository, and keep the snapshot that the open loaded to check
-- it. A caller that reads at once can use that snapshot and save a load.
openSnapshot :: FilePath -> IO (Either RepositoryError (Repository, Snapshot))
openSnapshot path = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  root <- liftIO (canonicalizePath path)
  bytes <- liftIO (boundedRead 256 (root </> "IDENTITY"))
  store <- either throwE pure (parseIdentity bytes)
  let repo = Repository root store
  snapshot <- ExceptT (loadSnapshot repo)
  pure (repo, snapshot)

readStoreIdentity :: FilePath -> IO (Either RepositoryError StoreId)
readStoreIdentity root =
  fmap join $
    tryWith RepositoryIO $
      parseIdentity <$> boundedRead 256 (root </> "IDENTITY")

identityBytes :: StoreId -> ByteString
identityBytes (StoreId store) = "akyuu-sync-repository-v1\n" <> encodeUtf8 (renderIdentifier store) <> "\n"

parseIdentity :: ByteString -> Either RepositoryError StoreId
parseIdentity bytes = do
  text <- first (const NotRepository) (decodeUtf8' bytes)
  store <- case T.lines text of
    ["akyuu-sync-repository-v1", value] -> StoreId <$> first (const NotRepository) (parseIdentifier value)
    _ -> Left NotRepository
  unless (identityBytes store == bytes) (Left NotRepository)
  pure store

-- | Capture the accepted checkpoint. A load reads the manifest and the events,
-- and checks their hashes and the causal graph. It does not read payloads:
-- every payload was checked when it entered the repository, and 'readMemory'
-- checks the hash of each one that it returns. 'verifyRepository' is the
-- complete check of the files on disk.
loadSnapshot :: Repository -> IO (Either RepositoryError Snapshot)
loadSnapshot repo = fmap (fmap fst) (loadSnapshotWithPack repo)

-- | Capture the accepted checkpoint together with the event pack state read
-- during validation, so a caller preparing a local write can pass both to
-- 'commitLocalFrom' or 'commitLocalCheckedFrom' without loading twice.
loadSnapshotWithPack :: Repository -> IO (Either RepositoryError (Snapshot, Pack))
loadSnapshotWithPack repo = loadSnapshotReusing UsePack repo Nothing

-- | Where a load takes event bytes from. The pack is a derived copy, so the
-- complete check reads the event files and ignores it.
data EventSource = UsePack | FilesOnly deriving (Eq)

-- A retry keeps the decoded events of its earlier attempt. It still reads and
-- hashes the bytes of every event again.
loadSnapshotReusing :: EventSource -> Repository -> Maybe Snapshot -> IO (Either RepositoryError (Snapshot, Pack))
loadSnapshotReusing source repo@(Repository root store) cached = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  identity <- liftIO (boundedRead 256 (root </> "IDENTITY"))
  unless (identity == identityBytes store) (throwE IdentityMismatch)
  bytes <- readCurrentManifest repo (5 :: Int)
  checkpoint <- either (throwE . InvalidCheckpoint) pure (parseCheckpoint bytes)
  unless (checkpointStore checkpoint == store) (throwE IdentityMismatch)
  let previousState = case cached of
        Just old | Map.keysSet (State.events (snapshotState old)) `Set.isSubsetOf` checkpointEvents checkpoint -> snapshotState old
        _ -> State.empty store
  pack <- if source == UsePack then liftIO (readPack repo) else pure emptyPack
  let fromFile key@(EventId hash) = readChecked maxEventBytes (eventPath repo key) hash
  eventBytes <- traverse (\key -> (key,) <$> maybe (fromFile key) pure (Map.lookup key (packRecords pack))) (Set.toAscList (checkpointEvents checkpoint))
  let newBytes = filter (\(key, _) -> Map.notMember key (State.events previousState)) eventBytes
  state <- either (throwE . InvalidState) pure (State.extendBytes previousState newBytes)
  pure (Snapshot root checkpoint state, pack)

-- | The event pack is one append-only file that holds a copy of the accepted
-- event bytes, so a load opens one file and not one file for each event. Each
-- record is a four-byte big-endian length and the canonical bytes of an event.
-- The key of a record is the hash of its bytes, and a load takes only the
-- records that the manifest names. A wrong, torn or foreign record can
-- therefore never enter state: the load reads that event from its file. The
-- event files stay the durable copy. Only a writer that holds the mutation
-- lock changes the pack, after it has published CURRENT.
data Pack = Pack
  { packRecords :: Map EventId ByteString,
    -- | The length of the well-formed prefix.
    packValid :: Int,
    -- | The length of the file. It differs from 'packValid' after damage.
    packSize :: Int
  }

emptyPack :: Pack
emptyPack = Pack Map.empty 0 0

packPath :: Repository -> FilePath
packPath (Repository root _) = root </> "events.pack"

-- A pack larger than this is not read. Loads then use the event files.
maxPackBytes :: Int
maxPackBytes = 1024 * 1024 * 1024

readPack :: Repository -> IO Pack
readPack repo = fmap (either (const emptyPack) id) $ tryWith (id :: IOException -> IOException) $ ifMissing emptyPack $ do
  bytes <- boundedRead maxPackBytes (packPath repo)
  pure $
    if BS.length bytes > maxPackBytes
      then emptyPack {packSize = BS.length bytes}
      else go bytes 0 Map.empty
  where
    go bytes offset records
      | BS.length bytes - offset < 4 = Pack records offset (BS.length bytes)
      | size > maxEventBytes || BS.length bytes - offset - 4 < size = Pack records offset (BS.length bytes)
      | otherwise = go bytes (offset + 4 + size) (Map.insert (EventId (Id.hashBytes record)) record records)
      where
        size = BS.foldl' (\total byte -> total * 256 + fromIntegral byte) 0 (BS.take 4 (BS.drop offset bytes))
        record = BS.take size (BS.drop (offset + 4) bytes)

packRecord :: ByteString -> ByteString
packRecord bytes = BS.pack [fromIntegral (size `div` 16777216), fromIntegral (size `div` 65536), fromIntegral (size `div` 256), fromIntegral size] <> bytes
  where
    size = BS.length bytes

-- | Add the accepted events that the pack lacks. The caller holds the mutation
-- lock and loaded the pack before it took the lock. An unchanged, well-formed
-- pack takes an append. Any other pack is damaged or belongs to an earlier
-- repair, so the writer replaces it with a complete one. The pack is a
-- derived copy: a failure here never rejects the accepted publication.
updatePack :: Repository -> Pack -> State -> IO ()
updatePack repo pack state = ignoreIO $ do
  size <- ifMissing 0 (withBinaryFile (packPath repo) ReadMode (fmap fromIntegral . hFileSize))
  let table = State.events state
      missing = Map.withoutKeys table (Map.keysSet (packRecords pack))
      records = BS.concat . map (packRecord . renderEvent) . Map.elems
  if size > maxPackBytes
    then pure ()
    else
      if size == packValid pack && packValid pack == packSize pack
        then unless (Map.null missing) (BS.appendFile (packPath repo) (records missing))
        else atomicWriteWith (const (pure ())) (packPath repo) (records table)

-- | Read and check every accepted file: each event and payload hash, each
-- memory, each payload link, and the residency of evicted payloads. The cost
-- grows with the inventory. Collection uses it, because eviction acts on the
-- whole payload graph.
verifyRepository :: Repository -> IO (Either RepositoryError Snapshot)
verifyRepository repo = fmap (fmap fst) (loadSnapshotMemories repo)

loadSnapshotMemories :: Repository -> IO (Either RepositoryError (Snapshot, Map Id Memory))
loadSnapshotMemories repo = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  (snapshot, _) <- ExceptT (loadSnapshotReusing FilesOnly repo Nothing)
  let checkpoint = snapshotCheckpoint snapshot
      state = snapshotState snapshot
  memories <- loadMemories repo (checkpointObjects checkpoint)
  validatePayloads state memories
  unless (Set.null (evictedObjects checkpoint `Set.intersection` retained 1 checkpoint state memories)) (throwE InvalidResidency)
  pure (snapshot, memories)

-- A writer keeps the manifest that it replaced, and prunes older ones. A reader
-- that loses this race sees a missing manifest and a changed pointer: read the
-- pointer again. A missing manifest under an unchanged pointer is damage.
readCurrentManifest :: Repository -> Int -> ExceptT RepositoryError IO ByteString
readCurrentManifest repo@(Repository root _) tries = do
  digest <- pointerNow
  found <- ExceptT (ifMissing (Right Nothing) (fmap Just <$> runExceptT (readChecked maxCheckpointBytes (checkpointPath repo (CheckpointId digest)) digest)))
  case found of
    Just bytes -> pure bytes
    Nothing -> do
      later <- pointerNow
      if later /= digest && tries > 1
        then readCurrentManifest repo (tries - 1)
        else throwE (if later /= digest then RepositoryBusy else MissingCheckpoint (CheckpointId digest))
  where
    pointerNow = liftIO (boundedRead 128 (root </> "CURRENT")) >>= either throwE pure . parsePointer

parsePointer :: ByteString -> Either RepositoryError Id
parsePointer bytes = do
  text <- first (const InvalidPointer) (decodeUtf8' bytes)
  digest <- first (const InvalidPointer) (Id.parse (T.dropEnd 1 text))
  unless (encodeUtf8 (Id.render digest <> "\n") == bytes) (Left InvalidPointer)
  pure digest

commitLocal :: Repository -> Version -> Event -> [(Id, ByteString)] -> IO (Either RepositoryError Snapshot)
commitLocal = commitLocalWith (const (pure ()))

-- | Like 'commitLocal', reusing a @(Snapshot, Pack)@ that the caller already
-- loaded on the first attempt. Under the mutation lock, IDENTITY and CURRENT
-- are still checked against the snapshot, and any concurrent change triggers
-- a fresh reload.
commitLocalFrom :: Repository -> (Snapshot, Pack) -> Version -> Event -> [(Id, ByteString)] -> IO (Either RepositoryError Snapshot)
commitLocalFrom repo preloaded expected event payloads =
  transactFrom (const (pure ())) repo (Just preloaded) payloads (first InvalidState . State.applyLocal expected event)

-- | Check read dependencies under the target's mutation lock.
commitLocalChecked :: Repository -> Version -> Event -> [(Id, ByteString)] -> [(Resource, Version)] -> IO (Either RepositoryError Snapshot)
commitLocalChecked repo expected event payloads checks = transact (const (pure ())) repo payloads $ \state -> do
  traverse_ (\(resource, token) -> unless (State.version state resource == token) (Left (InvalidState (StaleDependency resource)))) checks
  first InvalidState (State.applyLocal expected event state)

-- | Like 'commitLocalChecked', reusing a caller-loaded @(Snapshot, Pack)@ on
-- the first attempt.
commitLocalCheckedFrom :: Repository -> (Snapshot, Pack) -> Version -> Event -> [(Id, ByteString)] -> [(Resource, Version)] -> IO (Either RepositoryError Snapshot)
commitLocalCheckedFrom repo preloaded expected event payloads checks = transactFrom (const (pure ())) repo (Just preloaded) payloads $ \state -> do
  traverse_ (\(resource, token) -> unless (State.version state resource == token) (Left (InvalidState (StaleDependency resource)))) checks
  first InvalidState (State.applyLocal expected event state)

commitLocalWith :: FaultHook -> Repository -> Version -> Event -> [(Id, ByteString)] -> IO (Either RepositoryError Snapshot)
commitLocalWith hook repo expected event payloads = transact hook repo payloads $ \old ->
  first InvalidState (State.applyLocal expected event old)

-- | Merge into the latest checkpoint under the lock. Until transport supplies
-- verified publication receipts, all newly accepted events and objects stay pending.
importState :: Repository -> State -> [(Id, ByteString)] -> IO (Either RepositoryError Snapshot)
importState = importStateWith (const (pure ()))

importStateWith :: FaultHook -> Repository -> State -> [(Id, ByteString)] -> IO (Either RepositoryError Snapshot)
importStateWith hook repo incoming payloads = transact hook repo payloads (first InvalidState . (`State.merge` incoming))

-- | Load the checkpoint before taking the writer lock. A matching CURRENT and
-- identity bind that snapshot to publication. A changed pointer releases the
-- lock and retries from fresh disk state, at most three times.
-- Resource/dependency versions are still checked by advance under the lock.
-- The accepted inventory was checked when it entered. A transaction checks
-- what it adds: new events, new payloads, and their links into the inventory.
transact :: FaultHook -> Repository -> [(Id, ByteString)] -> (State -> Either RepositoryError State) -> IO (Either RepositoryError Snapshot)
transact hook repo = transactFrom hook repo Nothing

transactFrom :: FaultHook -> Repository -> Maybe (Snapshot, Pack) -> [(Id, ByteString)] -> (State -> Either RepositoryError State) -> IO (Either RepositoryError Snapshot)
transactFrom hook repo@(Repository root store) preloaded payloads advance = fmap join $ tryWith RepositoryIO $ retry (maybe (3 :: Int) (const 4) preloaded) preloaded Nothing
  where
    retry 0 _ _ = pure (Left RepositoryBusy)
    retry remaining initial cached = runExceptT $ do
      (old, pack) <- maybe (ExceptT (loadSnapshotReusing UsePack repo cached)) pure initial
      liftIO (hook (SnapshotValidated (snapshotId old)))
      outcome <- ExceptT $ withMutation root RepositoryBusy RepositoryIO $ \_ -> runExceptT $ do
        identity <- liftIO (boundedRead 256 (root </> "IDENTITY"))
        unless (identity == identityBytes store) (throwE IdentityMismatch)
        pointer <- liftIO (boundedRead 128 (root </> "CURRENT"))
        digest <- either throwE pure (parsePointer pointer)
        if CheckpointId digest /= snapshotId old
          then pure Nothing
          else Just <$> persist old pack
      maybe (ExceptT (retry (remaining - 1) Nothing (Just old))) pure outcome
    persist old pack = do
      state <- either throwE pure (advance (snapshotState old))
      supplied <- Map.fromList <$> traverse verifyPayload payloads
      let previous = snapshotCheckpoint old
          objectIds = checkpointObjects previous <> Map.keysSet supplied
          eventIds = Map.keysSet (State.events state)
          newPayloads = Map.withoutKeys supplied (checkpointObjects previous)
          newEvents = Map.withoutKeys (State.events state) (checkpointEvents previous)
          memoryOf digest = maybe (readParsed repo digest) (pure . snd) (Map.lookup digest supplied)
      validateAdded memoryOf state objectIds newEvents (Map.map snd newPayloads)
      base <-
        either (throwE . InvalidCheckpoint) pure $
          mkCheckpoint
            store
            eventIds
            objectIds
            (pendingEvents previous <> (eventIds `Set.difference` checkpointEvents previous))
            (pendingObjects previous <> (objectIds `Set.difference` checkpointObjects previous))
      -- No evicted payload was retained at the old checkpoint, at the depth
      -- of the collection that evicted it. Two things can newly retain one:
      -- the roots that this transaction adds, and an old event that moves to
      -- a lower generation. The second happens when a new event branches from
      -- an old ancestor, not from a head. The depth of the last collection is
      -- not recorded, so treat every old event that moves closer to a head as
      -- a root. A plain append or a concurrent write on one head moves none.
      let previousState = snapshotState old
          touched = Set.toList (Set.fromList [resource | event <- Map.elems newEvents, resource@(RefResource _) <- [resourceOf (Event.eventAction event)]])
          before = generationDistances maxRetentionDepth previousState touched
          after = generationDistances maxRetentionDepth state touched
          closer =
            [ event
            | (key, distance) <- Map.toList after,
              Just event <- [Map.lookup key (State.events previousState)],
              maybe True (distance <) (Map.lookup key before)
            ]
          newRoots =
            Set.fromList (concatMap (actionPayloads . Event.eventAction) (Map.elems newEvents <> closer))
              <> Map.keysSet newPayloads
      restored <-
        if Set.null (evictedObjects previous)
          then pure Set.empty
          else Set.intersection (evictedObjects previous) <$> reachable memoryOf objectIds newRoots
      let gone = evictedObjects previous `Set.difference` restored
      checkpoint <- either (throwE . InvalidCheckpoint) pure (withEvicted gone base)
      -- Accepted files became durable before their old CURRENT publication.
      -- Only new payloads and restored copies need a save.
      -- Prepared but unaccepted files still pass through prepareImmutable and
      -- one directory flush, including retries after a rename interrupted by death.
      saveDirectory
        (root </> "objects")
        ( [prepareImmutable hook (MemoryFile digest) (objectPath repo digest) bytes | (digest, (bytes, _)) <- Map.toAscList newPayloads]
            <> [readObjectBytes repo digest >>= prepareImmutable hook (MemoryFile digest) (objectPath repo digest) | digest <- Set.toAscList restored]
        )
      saveDirectory
        (root </> "events")
        [prepareImmutable hook (EventFile key) (eventPath repo key) (renderEvent event) | (key, event) <- Map.toAscList newEvents]
      saveCheckpoint hook repo checkpoint
      publishCurrent hook repo checkpoint
      pruneCheckpoints repo [checkpointId checkpoint, snapshotId old]
      liftIO (updatePack repo pack state)
      pure (Snapshot root checkpoint state)

verifyPayload :: (Id, ByteString) -> ExceptT RepositoryError IO (Id, (ByteString, Memory))
verifyPayload (digest, bytes) = do
  when (BS.length bytes > maxPayloadBytes) (throwE (OversizedData (T.unpack (Id.render digest))))
  unless (Id.hashBytes bytes == digest) (throwE (CorruptData (T.unpack (Id.render digest))))
  memory <- either (throwE . InvalidMemory digest) pure (parseMemory bytes)
  pure (digest, (bytes, memory))

-- | Validate a complete transport inventory before a live import or join.
verifyIncoming :: StoreId -> [(EventId, ByteString)] -> [(Id, ByteString)] -> IO (Either RepositoryError State)
verifyIncoming store eventBytes payloads = runExceptT $ do
  state <- either (throwE . InvalidState) pure (State.fromBytes store eventBytes)
  memories <- Map.fromList <$> traverse verifyPayload payloads
  validatePayloads state (Map.map snd memories)
  pure state

validatePayloads :: State -> Map Id Memory -> ExceptT RepositoryError IO ()
validatePayloads state memories = do
  traverse_ (\digest -> unless (Map.member digest memories) (throwE (MissingPayload digest))) (concatMap (actionPayloads . Event.eventAction) (Map.elems (State.events state)))
  traverse_ checkMemory (Map.toAscList memories)
  traverse_ checkLog (Map.toAscList (State.events state))
  where
    checkLog (eventId, event) = case Event.eventAction event of
      AppendLog _ digest -> case Map.lookup digest memories of
        Nothing -> throwE (MissingPayload digest)
        Just memory -> do
          let linked = Set.fromList [target edge | edge <- Set.toList (memEdges memory), kind edge == Follows]
              parents = [value | parent <- Set.toList (Event.eventParents event), Just previous <- [Map.lookup parent (State.events state)], value <- actionPayloads (Event.eventAction previous)]
          traverse_ (\parent -> unless (parent `Set.member` linked) (throwE (MissingLogPredecessor eventId parent))) parents
      _ -> pure ()
    checkMemory (digest, memory) = traverse_ (checkEdge digest) (Set.toAscList (memEdges memory))
    checkEdge source edge = when (retains (kind edge) && Map.notMember (target edge) memories) (throwE (MissingRetainedTarget source (target edge)))

-- | The checks of 'validatePayloads', for the part that a transaction adds.
-- Old events and payloads keep the checks that they passed at entry, and the
-- inventory only grows, so their links stay satisfied.
validateAdded :: (Id -> ExceptT RepositoryError IO Memory) -> State -> Set.Set Id -> Map EventId Event -> Map Id Memory -> ExceptT RepositoryError IO ()
validateAdded memoryOf state objects newEvents newPayloads = do
  traverse_ (\digest -> unless (digest `Set.member` objects) (throwE (MissingPayload digest))) (concatMap (actionPayloads . Event.eventAction) (Map.elems newEvents))
  traverse_ (\(digest, memory) -> traverse_ (checkEdge digest) (Set.toAscList (memEdges memory))) (Map.toAscList newPayloads)
  traverse_ checkLog (Map.toAscList newEvents)
  where
    checkEdge source edge = when (retains (kind edge) && Set.notMember (target edge) objects) (throwE (MissingRetainedTarget source (target edge)))
    checkLog (eventId, event) = case Event.eventAction event of
      AppendLog _ digest -> do
        memory <- memoryOf digest
        let linked = Set.fromList [target edge | edge <- Set.toList (memEdges memory), kind edge == Follows]
            parents = [value | parent <- Set.toList (Event.eventParents event), Just previous <- [Map.lookup parent (State.events state)], value <- actionPayloads (Event.eventAction previous)]
        traverse_ (\parent -> unless (parent `Set.member` linked) (throwE (MissingLogPredecessor eventId parent))) parents
      _ -> pure ()

-- | Every accepted payload that the roots retain, through retaining edges.
-- It reads only the memories on the way.
reachable :: (Id -> ExceptT RepositoryError IO Memory) -> Set.Set Id -> Set.Set Id -> ExceptT RepositoryError IO (Set.Set Id)
reachable memoryOf objects = go Set.empty
  where
    go seen pending = case Set.minView pending of
      Nothing -> pure seen
      Just (digest, rest)
        | digest `Set.member` seen || digest `Set.notMember` objects -> go seen rest
        | otherwise -> do
            memory <- memoryOf digest
            let children = Set.fromList [target edge | edge <- Set.toList (memEdges memory), retains (kind edge)]
            go (Set.insert digest seen) (rest <> children)

loadMemories :: Repository -> Set.Set Id -> ExceptT RepositoryError IO (Map Id Memory)
loadMemories repo ids = Map.fromList <$> traverse (\digest -> (digest,) <$> readParsed repo digest) (Set.toAscList ids)

readParsed :: Repository -> Id -> ExceptT RepositoryError IO Memory
readParsed repo digest = readObjectBytes repo digest >>= either (throwE . InvalidMemory digest) pure . parseMemory

-- | Explicit reads are scoped to the captured checkpoint, never directory listings.
readMemory :: Snapshot -> Id -> IO (Either RepositoryError Memory)
readMemory snapshot digest = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  unless (digest `Set.member` checkpointObjects (snapshotCheckpoint snapshot)) (throwE (UnacceptedObject digest))
  let repo = Repository (snapshotRoot snapshot) (checkpointStore (snapshotCheckpoint snapshot))
  bytes <- readObjectBytes repo digest
  either (throwE . InvalidMemory digest) pure (parseMemory bytes)

-- | Hash-checked raw bytes of an accepted memory in the snapshot.
readMemoryBytes :: Snapshot -> Id -> IO (Either RepositoryError ByteString)
readMemoryBytes snapshot digest = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  unless (digest `Set.member` checkpointObjects (snapshotCheckpoint snapshot)) (throwE (UnacceptedObject digest))
  let repo = Repository (snapshotRoot snapshot) (checkpointStore (snapshotCheckpoint snapshot))
  readObjectBytes repo digest

-- Missing active copies fall back to the durable archive. An existing corrupt
-- copy is an error, never a reason to hide corruption behind another file.
readObjectBytes :: Repository -> Id -> ExceptT RepositoryError IO ByteString
readObjectBytes repo digest = ExceptT $ do
  local <- ifMissing Nothing (Just <$> runExceptT primary)
  maybe fallback pure local
  where
    primary = readChecked maxPayloadBytes (objectPath repo digest) digest
    fallback = runExceptT (readChecked maxPayloadBytes (archiveObjectPath repo digest) digest)

data CollectionPlan = CollectionPlan
  { collectionCheckpoint :: CheckpointId,
    collectionRetained :: Set.Set Id,
    collectionCandidates :: Set.Set Id,
    collectionEvicted :: Set.Set Id
  }
  deriving (Eq, Show)

planCollection :: Repository -> Int -> IO (Either RepositoryError CollectionPlan)
planCollection repo depth = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  (snapshot, memories) <- ExceptT (loadSnapshotMemories repo)
  either throwE pure (collectionPlan snapshot memories depth)

collectionPlan :: Snapshot -> Map Id Memory -> Int -> Either RepositoryError CollectionPlan
collectionPlan snapshot memories depth = do
  unless (depth >= 1 && depth <= maxRetentionDepth) (Left InvalidRetentionDepth)
  let checkpoint = snapshotCheckpoint snapshot
      live = retained depth checkpoint (snapshotState snapshot) memories
  pure (CollectionPlan (snapshotId snapshot) live (activeObjects checkpoint `Set.difference` live) (evictedObjects checkpoint))

-- | Prepare a complete durable local archive of one accepted checkpoint.
-- This is NOT acknowledgement of remote publication. Transport calls the
-- separate acknowledgement API only after it verifies remote inclusion.
-- Accepted inventories only grow and archive files are immutable. Preparation
-- therefore needs no mutation lock. Concurrent GC saves the same bytes before
-- unlinking an active copy, so readers can always use archive fallback.
-- Preparation saves the pending events and payloads. Every other accepted
-- entry left the pending sets through an acknowledgement, which checked its
-- archive copy.
archiveSnapshot :: Repository -> Snapshot -> IO (Either RepositoryError CheckpointId)
archiveSnapshot = archiveSnapshotWith (const (pure ()))

archiveSnapshotWith :: FaultHook -> Repository -> Snapshot -> IO (Either RepositoryError CheckpointId)
archiveSnapshotWith hook repo@(Repository root _) captured = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  current <- ExceptT (loadSnapshot repo)
  unless (snapshotRoot captured == root && included (snapshotCheckpoint captured) (snapshotCheckpoint current)) (throwE ArchiveNotAccepted)
  saveArchive PendingEntries hook repo captured
  pure (snapshotId captured)

-- | Archive exactly the remotely verified inventory, not newer local events.
-- Used by resumable joins before the first local registration is published.
archiveIncoming :: Repository -> State -> Set.Set Id -> IO (Either RepositoryError CheckpointId)
archiveIncoming repo@(Repository root store) state objects = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  current <- ExceptT (loadSnapshot repo)
  checkpoint <- either (throwE . InvalidCheckpoint) pure (mkCheckpoint (State.storeId state) (Map.keysSet (State.events state)) objects Set.empty Set.empty)
  unless (State.storeId state == store && included checkpoint (snapshotCheckpoint current)) (throwE ArchiveNotAccepted)
  memories <- loadMemories repo objects
  validatePayloads state memories
  let snapshot = Snapshot root checkpoint state
  saveArchive AllEntries (const (pure ())) repo snapshot
  pure (snapshotId snapshot)

included :: Checkpoint -> Checkpoint -> Bool
included part whole =
  checkpointStore part == checkpointStore whole
    && checkpointEvents part `Set.isSubsetOf` checkpointEvents whole
    && checkpointObjects part `Set.isSubsetOf` checkpointObjects whole

-- | Which entries of a checkpoint an archive preparation saves. A join and a
-- collection save all of them. They do not rely on an earlier archive.
data ArchiveScope = AllEntries | PendingEntries

saveArchive :: ArchiveScope -> FaultHook -> Repository -> Snapshot -> ExceptT RepositoryError IO ()
saveArchive scope hook repo@(Repository root _) snapshot = do
  liftIO (traverse_ (ensureDirectory hook . (root </>)) ["archive/objects", "archive/events", "archive/checkpoints"])
  let checkpoint = snapshotCheckpoint snapshot
      table = State.events (snapshotState snapshot)
      (objects, entries) = case scope of
        AllEntries -> (checkpointObjects checkpoint, table)
        PendingEntries -> (pendingObjects checkpoint, Map.restrictKeys table (pendingEvents checkpoint))
  saveDirectory
    (root </> "archive/objects")
    [readObjectBytes repo digest >>= prepareImmutable hook (ArchiveMemoryFile digest) (archiveObjectPath repo digest) | digest <- Set.toAscList objects]
  saveDirectory
    (root </> "archive/events")
    [prepareImmutable hook (ArchiveEventFile key) (archiveEventPath repo key) (renderEvent event) | (key, event) <- Map.toAscList entries]
  -- A manifest is the archive commit marker. It comes after every dependency.
  saveImmutable hook (ArchiveCheckpointFile (snapshotId snapshot)) (archiveCheckpointPath repo (snapshotId snapshot)) (renderCheckpoint checkpoint)

-- | Read an archive manifest, and check the archive copy of each of its
-- entries that is still pending in the given checkpoint. Those are the
-- entries whose obligations an acknowledgement clears. Each copy has the hash
-- of an accepted entry, so it has the bytes that passed the checks at entry.
loadArchive :: Repository -> CheckpointId -> Checkpoint -> ExceptT RepositoryError IO Checkpoint
loadArchive repo@(Repository _ store) key@(CheckpointId digest) current = do
  bytes <- readChecked maxCheckpointBytes (archiveCheckpointPath repo key) digest
  checkpoint <- either (throwE . InvalidCheckpoint) pure (parseCheckpoint bytes)
  unless (checkpointStore checkpoint == store) (throwE IdentityMismatch)
  traverse_ (\eventId@(EventId hash) -> readChecked maxEventBytes (archiveEventPath repo eventId) hash) (Set.toAscList (checkpointEvents checkpoint `Set.intersection` pendingEvents current))
  traverse_ (\i -> readChecked maxPayloadBytes (archiveObjectPath repo i) i) (Set.toAscList (checkpointObjects checkpoint `Set.intersection` pendingObjects current))
  pure checkpoint

-- | Internal transport boundary. The caller MUST already have verified that
-- the remote contains the archived checkpoint's complete event/payload sets.
-- The local archive is validated independently before obligations are cleared.
-- Newer local writes remain pending. There is deliberately no CLI/MCP command.
acknowledgePublished :: Repository -> CheckpointId -> IO (Either RepositoryError Snapshot)
acknowledgePublished = acknowledgePublishedWith (const (pure ()))

acknowledgePublishedWith :: FaultHook -> Repository -> CheckpointId -> IO (Either RepositoryError Snapshot)
acknowledgePublishedWith hook repo@(Repository root store) key = withMutation root RepositoryBusy RepositoryIO $ \_ -> runExceptT $ do
  current <- ExceptT (loadSnapshot repo)
  archived <- loadArchive repo key (snapshotCheckpoint current)
  liftIO (syncDir (takeDirectory (archiveCheckpointPath repo key)))
  let previous = snapshotCheckpoint current
  unless (included archived previous) (throwE ArchiveNotAccepted)
  base <- either (throwE . InvalidCheckpoint) pure (mkCheckpoint store (checkpointEvents previous) (checkpointObjects previous) (pendingEvents previous `Set.difference` checkpointEvents archived) (pendingObjects previous `Set.difference` checkpointObjects archived))
  checkpoint <- either (throwE . InvalidCheckpoint) pure (withEvicted (evictedObjects previous) base)
  saveCheckpoint hook repo checkpoint
  publishCurrent hook repo checkpoint
  pruneCheckpoints repo [checkpointId checkpoint, snapshotId current]
  pruneArchiveMarkers repo key archived
  pure (Snapshot root checkpoint (snapshotState current))

-- | Prepare the archive outside the lock, then recheck and recompute under
-- the mutation lock; never sweep a caller's stale plan. All accepted bytes
-- enter the durable archive before CURRENT permits eviction. Unlink follows
-- publication, so every old captured snapshot has fallback.
collect :: Repository -> CheckpointId -> Int -> IO (Either RepositoryError CollectionPlan)
collect = collectWith (const (pure ()))

collectWith :: FaultHook -> Repository -> CheckpointId -> Int -> IO (Either RepositoryError CollectionPlan)
collectWith hook repo@(Repository root _) expected depth = fmap join $ tryWith RepositoryIO $ runExceptT $ do
  unless (depth >= 1 && depth <= maxRetentionDepth) (throwE InvalidRetentionDepth)
  captured <- ExceptT (loadSnapshot repo)
  unless (snapshotId captured == expected) (throwE StaleCheckpoint)
  saveArchive AllEntries hook repo captured
  ExceptT $ withMutation root RepositoryBusy RepositoryIO $ \_ -> runExceptT $ do
    (current, memories) <- ExceptT (loadSnapshotMemories repo)
    unless (snapshotId current == expected) (throwE StaleCheckpoint)
    plan <- either throwE pure (collectionPlan current memories depth)
    let gone = (collectionEvicted plan <> collectionCandidates plan) `Set.difference` collectionRetained plan
        restored = collectionEvicted plan `Set.difference` gone
    saveDirectory
      (root </> "objects")
      [readObjectBytes repo digest >>= prepareImmutable hook (MemoryFile digest) (objectPath repo digest) | digest <- Set.toAscList restored]
    checkpoint <- either (throwE . InvalidCheckpoint) pure (withEvicted gone (snapshotCheckpoint current))
    saveCheckpoint hook repo checkpoint
    publishCurrent hook repo checkpoint
    pruneCheckpoints repo [checkpointId checkpoint, snapshotId current]
    -- A failed unlink is retryable: CURRENT already excludes these active copies.
    removal <- liftIO $ tryWith (CollectionIncomplete (checkpointId checkpoint)) $ do
      traverse_
        ( \digest -> do
            ifMissing () (removeFile (objectPath repo digest))
            hook (MemoryEvicted digest)
        )
        (Set.toAscList gone)
      syncDir (root </> "objects")
      hook EvictionsSynced
    either throwE pure removal
    pure plan {collectionCheckpoint = checkpointId checkpoint, collectionEvicted = gone}

saveCheckpoint :: FaultHook -> Repository -> Checkpoint -> ExceptT RepositoryError IO ()
saveCheckpoint hook repo checkpoint = saveImmutable hook (CheckpointFile (checkpointId checkpoint)) (checkpointPath repo (checkpointId checkpoint)) (renderCheckpoint checkpoint)

saveImmutable :: FaultHook -> WriteTarget -> FilePath -> ByteString -> ExceptT RepositoryError IO ()
saveImmutable hook target path bytes = do
  reused <- prepareImmutable hook target path bytes
  when reused (liftIO (syncDir (takeDirectory path)))

prepareImmutable :: FaultHook -> WriteTarget -> FilePath -> ByteString -> ExceptT RepositoryError IO Bool
prepareImmutable hook target path bytes = do
  existing <- liftIO (ifMissing Nothing (Just <$> boundedRead (BS.length bytes) path))
  case existing of
    Just old -> do
      unless (old == bytes) (throwE (CorruptData path))
      pure True
    Nothing -> do
      liftIO (atomicWriteWith (hook . WriteBoundary target) path bytes)
      pure False

-- | Save a batch of immutable files in one directory. A prior process can die
-- after a rename and before the directory flush, so if any file was already on
-- disk, flush the directory once after the batch.
saveDirectory :: FilePath -> [ExceptT RepositoryError IO Bool] -> ExceptT RepositoryError IO ()
saveDirectory directory actions = do
  reused <- sequence actions
  when (or reused) (liftIO (syncDir directory))

publishCurrent :: FaultHook -> Repository -> Checkpoint -> ExceptT RepositoryError IO ()
publishCurrent hook (Repository root _) checkpoint = do
  renamed <- liftIO (newIORef False)
  let key@(CheckpointId digest) = checkpointId checkpoint
      step boundary = do
        when (boundary == Renamed) (writeIORef renamed True)
        hook (WriteBoundary CurrentFile boundary)
  result <- liftIO (tryWith id (atomicWriteWith step (root </> "CURRENT") (encodeUtf8 (Id.render digest <> "\n"))))
  case result of
    Right () -> pure ()
    Left err -> do
      visible <- liftIO (readIORef renamed)
      throwE (if visible then PublicationUncertain key err else RepositoryIO err)

-- | Remove the archive commit markers whose inventory the acknowledged one
-- includes. Only acknowledgement reads a marker, and such a marker names
-- nothing that is not now published, so no later acknowledgement needs it.
-- Any other marker can belong to an archive that is still unpublished: keep
-- it. Inclusion decides, not file times: a stale snapshot can be archived
-- after a larger one. A marker that cannot be read is kept. Archive payloads
-- and events are not touched. Removal is best effort.
pruneArchiveMarkers :: Repository -> CheckpointId -> Checkpoint -> ExceptT RepositoryError IO ()
pruneArchiveMarkers repo@(Repository root _) (CheckpointId acknowledged) published = liftIO $ ignoreIO $ do
  let directory = root </> "archive" </> "checkpoints"
  files <- listDirectory directory
  forM_ [(file, digest) | file <- files, Right digest <- [Id.parse (T.pack file)], digest /= acknowledged] $ \(file, digest) -> ignoreIO $ do
    marker <- runExceptT (readChecked maxCheckpointBytes (archiveCheckpointPath repo (CheckpointId digest)) digest >>= either (throwE . InvalidCheckpoint) pure . parseCheckpoint)
    case marker of
      Right checkpoint | included checkpoint published -> removeFile (directory </> file)
      _ -> pure ()

-- | Remove superseded manifests. Each manifest names the whole inventory, so
-- an unpruned directory grows with writes times inventory size. Callers hold
-- the mutation lock and have published CURRENT, so no other manifest is in
-- preparation. Removal is best effort: a failure never rejects the accepted
-- publication, and a later write tries again. Archive manifests are separate.
pruneCheckpoints :: Repository -> [CheckpointId] -> ExceptT RepositoryError IO ()
pruneCheckpoints (Repository root _) keep = liftIO $ ignoreIO $ do
  let directory = root </> "checkpoints"
      kept = Set.fromList [T.unpack (Id.render digest) | CheckpointId digest <- keep]
      manifest file = either (const False) (const True) (Id.parse (T.pack file))
  files <- listDirectory directory
  traverse_ (\file -> ignoreIO (removeFile (directory </> file))) [file | file <- files, manifest file, file `Set.notMember` kept]

objectPath :: Repository -> Id -> FilePath
objectPath (Repository root _) digest = root </> "objects" </> T.unpack (Id.render digest)

eventPath :: Repository -> EventId -> FilePath
eventPath (Repository root _) (EventId digest) = root </> "events" </> T.unpack (Id.render digest)

checkpointPath :: Repository -> CheckpointId -> FilePath
checkpointPath (Repository root _) (CheckpointId digest) = root </> "checkpoints" </> T.unpack (Id.render digest)

archiveObjectPath :: Repository -> Id -> FilePath
archiveObjectPath (Repository root _) digest = root </> "archive" </> "objects" </> T.unpack (Id.render digest)

archiveEventPath :: Repository -> EventId -> FilePath
archiveEventPath (Repository root _) (EventId digest) = root </> "archive" </> "events" </> T.unpack (Id.render digest)

archiveCheckpointPath :: Repository -> CheckpointId -> FilePath
archiveCheckpointPath (Repository root _) (CheckpointId digest) = root </> "archive" </> "checkpoints" </> T.unpack (Id.render digest)

readChecked :: Int -> FilePath -> Id -> ExceptT RepositoryError IO ByteString
readChecked limit path digest = do
  bytes <- liftIO (boundedRead limit path)
  when (BS.length bytes > limit) (throwE (OversizedData path))
  unless (Id.hashBytes bytes == digest) (throwE (CorruptData path))
  pure bytes

-- Read at most one extra byte to detect oversized input without allocating it all.
boundedRead :: Int -> FilePath -> IO ByteString
boundedRead limit path = withBinaryFile path ReadMode $ \handle -> do
  size <- hFileSize handle
  hGetBounded (limit + 1) size handle

ensureDirectory :: FaultHook -> FilePath -> IO ()
ensureDirectory hook path = do
  exists <- doesDirectoryExist path
  unless exists $ do
    let parent = takeDirectory path
    when (parent /= path) (ensureDirectory hook parent)
    result <- tryWith id (createDirectory path)
    case result of
      Left err | not (isAlreadyExistsError err) -> ioError err
      Left err -> do
        nowDir <- doesDirectoryExist path
        unless nowDir (ioError err)
      Right () -> pure ()
    hook (DirectoryCreated path)
    when (parent /= path) (syncDir parent)
