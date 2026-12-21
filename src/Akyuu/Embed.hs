{-# LANGUAGE OverloadedStrings #-}

-- | Search by meaning: vectors for the bodies of the memories.
--
-- Akyuu runs no model and names none. A person sets a command. The command
-- reads a text on stdin and writes a vector on stdout, so any runtime can sit
-- behind it (LM Studio, Ollama, llama.cpp, MLX, a script). The command, the
-- key of its vectors and the prefixes of the model come from a profile of the
-- config (see "Akyuu.Config"). akyuu puts the prefix of the role before the
-- text. The command also gets @AKYUU_EMBED_ROLE=query@ or @document@.
--
-- An embedding is derived data that is keyed by an 'Id', and an 'Id' names
-- one text, so a vector is never out of date. The vectors are in their own
-- file (@embeddings.sqlite@ in the root of the store), not in the cache: the
-- cache is thrown away often, and a vector costs a model call. The model is
-- part of the key. A vector from another model is never compared.
--
-- This module has the pure parts (vectors, similarity, fusion, the formats)
-- and the parts that run the command and keep the table.
module Akyuu.Embed
  ( -- * Vectors
    Vector,
    cosine,
    cosineWithNorms,
    norm,
    encodeVector,
    decodeVector,
    parseVector,
    rankBySimilarity,
    chunkText,
    maxChunks,
    fuse,

    -- * The command
    Embedder (..),
    Role (..),
    embedderFromConfig,
    loadEmbedder,
    fingerprint,
    runEmbedder,
    chunksFor,
    embedChunks,
    embedText,
    embedOptional,
    embedOptionalWith,
    embedOptionalFromConfig,
    embedChunksOptional,
    embedChunksOptionalStatus,

    -- * The table
    VectorStore,
    vectorsPath,
    openVectors,
    closeVectors,
    putVectors,
    putVectorsWithFingerprint,
    loadVectors,
    storedIds,
    pruneVectors,
    recordFingerprint,
    storedFingerprint,
  )
where

import Akyuu.Anchor (closeInherited, whileParentLives)
import Akyuu.Config (Config (cfgEmbed), EmbedSettings (esArgs, esCommand, esCommandEnv, esDocumentPrefix, esKey, esMaxChars, esMin, esProfile, esQueryPrefix, esTimeout), loadConfig)
import Akyuu.Fs (ignoreIO, tryAs, tryWith)
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, bracket, bracketOnError, evaluate, finally, mask, mask_, onException, try)
import Control.Monad (forM_, void)
import Data.Aeson (Value (Array, Number, Object))
import Data.Aeson qualified as A
import Data.Aeson.KeyMap qualified as KM
import Data.Bits (shiftL, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (floatLE, toLazyByteString)
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BS
import Data.Char (isAlphaNum)
import Data.List (sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Ord (Down (Down))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Vector.Unboxed qualified as V
import Data.Word (Word64)
import Database.SQLite.Simple (Connection, Only (Only), SQLError, close, execute, execute_, open, query, query_, withImmediateTransaction)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.Float (castWord32ToFloat, float2Double)
import System.Exit (ExitCode (ExitFailure, ExitSuccess))
import System.FilePath ((</>))
import System.IO (hClose, hSetBinaryMode)
import System.Posix.Files (setFileMode)
import System.Posix.Signals (sigKILL, sigTERM, signalProcess, signalProcessGroup)
import System.Posix.Types (ProcessID)
import System.Process (CreateProcess (close_fds, create_group, env, std_err, std_in, std_out), ProcessHandle, StdStream (CreatePipe), createProcess, getPid, getProcessExitCode, proc)
import System.Timeout (timeout)

-- | A vector of one model, unboxed: a search reads every number of every
-- vector of the store.
type Vector = V.Vector Float

-- Pure parts -----------------------------------------------------------

-- | The cosine similarity of two vectors, from -1 to 1. A zero vector, and
-- vectors of two lengths, give 0. This function is pure.
cosine :: Vector -> Vector -> Double
cosine a b = cosineWithNorms (a, norm a) (b, norm b)

-- | 'cosine' of two vectors with their lengths ('norm'), for a caller that
-- compares one vector with many.
cosineWithNorms :: (Vector, Double) -> (Vector, Double) -> Double
cosineWithNorms (a, na) (b, nb)
  | V.length a /= V.length b || na == 0 || nb == 0 = 0
  | otherwise = dot a b / (na * nb)

-- | The length of a vector as a direction in space.
norm :: Vector -> Double
norm v = sqrt (dot v v)

-- The sum is in Double: the error of a Float sum grows with the length. This
-- is the inner loop of a search, and a fold over 'V.zipWith' is much slower.
dot :: Vector -> Vector -> Double
dot a b = go 0 0
  where
    n = min (V.length a) (V.length b)
    go :: Int -> Double -> Double
    go !i !s
      | i >= n = s
      | otherwise = go (i + 1) (s + float2Double (V.unsafeIndex a i) * float2Double (V.unsafeIndex b i))

-- | A vector as bytes: 4 bytes for each number, little-endian IEEE 754.
encodeVector :: Vector -> ByteString
encodeVector = BL.toStrict . toLazyByteString . foldMap floatLE . V.toList

-- | The inverse of 'encodeVector'. 'Nothing' if the length is not a multiple
-- of 4.
decodeVector :: ByteString -> Maybe Vector
decodeVector bs
  | BS.length bs `mod` 4 /= 0 = Nothing
  | otherwise = Just (V.generate (BS.length bs `div` 4) number)
  where
    number n = castWord32ToFloat (byte 0 .|. byte 1 .|. byte 2 .|. byte 3)
      where
        byte k = fromIntegral (BS.unsafeIndex bs (4 * n + k)) `shiftL` (8 * k)

-- | Read the output of a command. Four shapes are accepted, so that the
-- answer of a model server can be used as it is:
--
-- * a JSON array of numbers;
-- * @{"embedding": [...]}@ (Ollama);
-- * @{"embeddings": [[...]]}@ (Ollama, the first vector);
-- * @{"data": [{"embedding": [...]}]}@ (OpenAI, LM Studio, llama.cpp).
--
-- Anything else, and an empty vector, is an error with a text.
parseVector :: ByteString -> Either Text Vector
parseVector bs = case A.eitherDecodeStrict bs of
  Left _ -> Left "The embedding command did not print JSON."
  Right v -> maybe (Left "The embedding command printed JSON that has no vector.") nonEmpty (find' v)
  where
    nonEmpty [] = Left "The embedding command printed an empty vector."
    nonEmpty xs = Right (V.fromList xs)
    find' v = case v of
      Array xs | all isNum xs -> nums xs
      Object o ->
        firstJust
          [ KM.lookup "embedding" o >>= find',
            KM.lookup "embeddings" o >>= firstElem >>= find',
            KM.lookup "data" o >>= firstElem >>= find'
          ]
      _ -> Nothing
    isNum (Number _) = True
    isNum _ = False
    nums xs = traverse (\x -> case x of Number n -> Just (realToFrac n); _ -> Nothing) (foldr (:) [] xs)
    firstElem (Array xs) = case foldr (:) [] xs of
      (x : _) -> Just x
      [] -> Nothing
    firstElem _ = Nothing
    firstJust = foldr (\m r -> maybe r Just m) Nothing

-- | The memories ordered by cosine similarity to the query, best first,
-- with the similarity. Vectors of another length than the query are left
-- out. This function is pure.
--
-- A memory can have several vectors (one for each chunk of a long text). It
-- appears once, with the best of them.
rankBySimilarity :: Vector -> [(Id, Vector)] -> [(Id, Double)]
rankBySimilarity q vs =
  sortOn (\(i, s) -> (Down s, i)) (Map.toList (Map.fromListWith max [(i, sim v) | (i, v) <- vs, V.length v == V.length q]))
  where
    query' = (q, norm q)
    sim v = cosineWithNorms query' (v, norm v)

-- | The most chunks of one memory that get a vector. A longer memory is
-- embedded from its start: that is its first 'maxChunks' chunks.
maxChunks :: Int
maxChunks = 8

-- | Cut a text into chunks of at most @n@ characters, for a model with a
-- limited input. The cuts are at blank lines where they can be, so a
-- paragraph stays whole; a paragraph longer than @n@ is cut at @n@. A text
-- that fits is one chunk. An empty text is one empty chunk. This function is
-- pure.
chunkText :: Int -> Text -> [Text]
chunkText n t
  | T.length t <= n = [t]
  | otherwise = pack' 0 [] (concatMap hard (T.splitOn "\n\n" t))
  where
    hard p
      | T.length p <= n = [p]
      | otherwise = T.chunksOf n p
    pack' _ acc [] = [T.intercalate "\n\n" (reverse acc) | not (null acc)]
    pack' accLen acc (p : ps)
      | null acc = pack' lp [p] ps
      | accLen + 2 + lp <= n = pack' (accLen + 2 + lp) (p : acc) ps
      | otherwise = T.intercalate "\n\n" (reverse acc) : pack' lp [p] ps
      where
        lp = T.length p

-- | Reciprocal rank fusion of ranked lists: a memory scores @1 / (60 + r)@
-- in each list (r from 1), and the scores add. The order is by score, and
-- an equal score keeps the place in the first list that has the memory. The
-- sum does not use the scores of the lists, so lists with different scales
-- (bm25 and cosine) can be joined. This function is pure.
fuse :: [[Id]] -> [Id]
fuse lists = map fst (sortOn (\(i, s) -> (Down s, firstSeen i)) (Map.toList scores))
  where
    scores = Map.fromListWith (+) [(i, 1 / (60 + fromIntegral r)) | l <- lists, (r, i) <- zip [1 :: Int ..] l] :: Map.Map Id Double
    firstSeen i = Map.findWithDefault (maxBound :: Int) i order
    order = Map.fromListWith min [(i, k) | (k, i) <- zip [0 ..] (concat lists)]

-- The command ----------------------------------------------------------

-- | How to make vectors: a profile of the config ("Akyuu.Config"), with
-- every default filled in.
data Embedder = Embedder
  { embCommand :: Text,
    -- | The key of the vectors.
    embModel :: Text,
    -- | Seconds for one call.
    embTimeout :: Int,
    -- | The most characters of a text that the command gets.
    embMaxChars :: Int,
    -- | Put before the text of a search.
    embQueryPrefix :: Text,
    -- | Put before the text of a memory.
    embDocumentPrefix :: Text,
    -- | The lowest cosine similarity that counts as near.
    embMin :: Maybe Double,
    -- | The arguments of the profile, for the fingerprint.
    embArgs :: [(Text, Text)],
    -- | The environment of the command.
    embEnv :: [(String, String)],
    -- | The name of the profile.
    embProfile :: Text
  }
  deriving (Eq, Show)

-- | Who the text is for: the memory that is stored, or the words of a search.
data Role = Document | QueryText
  deriving (Eq, Show)

-- | The embedder of a config, or 'Nothing' if search by meaning is off.
embedderFromConfig :: Config -> Maybe Embedder
embedderFromConfig = fmap fromSettings . cfgEmbed
  where
    fromSettings s =
      Embedder
        { embCommand = esCommand s,
          embModel = esKey s,
          embTimeout = esTimeout s,
          embMaxChars = esMaxChars s,
          embQueryPrefix = esQueryPrefix s,
          embDocumentPrefix = esDocumentPrefix s,
          embMin = esMin s,
          embArgs = esArgs s,
          embEnv = esCommandEnv s,
          embProfile = esProfile s
        }

-- | Load the config file and the environment, and give their embedder. 'Nothing' if search
-- by meaning is off, or if the config cannot be read (the commands that need
-- the config say why).
loadEmbedder :: IO (Maybe Embedder)
loadEmbedder = either (const Nothing) embedderFromConfig <$> loadConfig

-- | What makes the vectors of a key what they are: the command, its
-- arguments and the prefixes. Two embedders with one key and two
-- fingerprints make vectors that should not be compared. The hashes of Nix
-- store paths in the command are left out, because a rebuild of the same
-- script changes them; a model file keeps its path, because its hash is the
-- hash of the model. This function is pure.
fingerprint :: Embedder -> Text
fingerprint e =
  Id.render . Id.hashBytes . encodeUtf8 . T.intercalate "\0" $
    [withoutStoreHashes (embCommand e), embQueryPrefix e, embDocumentPrefix e]
      <> [k <> "=" <> v | (k, v) <- sortOn fst (embArgs e)]

-- | @/nix/store/<32 characters>-name@ becomes @/nix/store/name@.
withoutStoreHashes :: Text -> Text
withoutStoreHashes t = case T.breakOn store t of
  (pre, rest)
    | T.null rest -> t
    | otherwise ->
        let after = T.drop (T.length store) rest
            (h, r) = T.splitAt 33 after
         in if T.length h == 33 && T.last h == '-' && T.all isAlphaNum (T.init h)
              then pre <> store <> withoutStoreHashes r
              else pre <> store <> withoutStoreHashes after
  where
    store = "/nix/store/"

-- | Run the command on a text and read the vector. The prefix of the role
-- goes before the text. Command failures become 'Left'; cancellation and
-- a deadline imposed by the caller still propagate.
runEmbedder :: Embedder -> Role -> Text -> IO (Either Text Vector)
runEmbedder e role t = do
  let (role', prefix) = case role of
        Document -> ("document", embDocumentPrefix e)
        QueryText -> ("query", embQueryPrefix e)
      -- Keep an anchor shell alive and unreaped until we decide whether to
      -- leave detached background children running (on success) or kill the
      -- process group (on failure), so its PID cannot be recycled before
      -- group cleanup signals are sent. If this process is killed first, the
      -- anchor ends without a signal to the group, for the same reason.
      anchorScript =
        closeInherited
          <> "cmd=$1; shift; (eval -- \"$cmd\") 2>/dev/null; code=$?; exec 0<&- 1>&-; printf '%s\\n' \"$code\" >&2; exec 2>&-; "
          <> whileParentLives
      proc' =
        (proc "sh" ["-c", anchorScript, "akyuu-embed", T.unpack (embCommand e)])
          { std_in = CreatePipe,
            std_out = CreatePipe,
            std_err = CreatePipe,
            env = Just (("AKYUU_EMBED_ROLE", role') : filter ((/= "AKYUU_EMBED_ROLE") . fst) (embEnv e)),
            -- Its own process group, so that a timeout stops the children too
            -- (the curl of a script), not only the shell. Keep close_fds False
            -- because process scans up to RLIMIT_NOFILE (often 1M on Linux CI
            -- and high on Darwin); anchorScript closes /dev/fd/* instead.
            create_group = True,
            close_fds = False
          }
      input = encodeUtf8 (prefix <> T.take (embMaxChars e) t)
      parseExit bytes = case BC.readInt bytes of
        Just (0, rest) | rest == "\n" -> Just ExitSuccess
        Just (n, rest) | rest == "\n" && n > 0 && n <= 255 -> Just (ExitFailure n)
        _ -> Nothing
      start = do
        p@(_, _, _, ph) <- createProcess proc'
        pid <- getPid ph
        pure (p, pid)
      clean ((mi, mo, me, _), _) =
        forM_ [mi, mo, me] (mapM_ (ignoreIO . hClose))
      go = mask $ \restore -> do
        resource@((mi, mo, me, ph), pid) <- start
        flip finally (clean resource) $ do
          outcome <- flip onException (stopGroup pid ph) $ restore $ case (mi, mo, me) of
            (Just hin, Just hout, Just herr) -> do
              hSetBinaryMode hin True
              hSetBinaryMode hout True
              hSetBinaryMode herr True
              -- A command that exits before it reads its input closes the pipe.
              _ <- try (BS.hPut hin input) :: IO (Either IOException ())
              _ <- try (hClose hin) :: IO (Either IOException ())
              out <- BS.hGetContents hout
              statusBytes <- BS.hGetContents herr
              evaluate (out, parseExit statusBytes)
            _ -> ioError (userError "no pipes")
          case outcome of
            (out, Just ExitSuccess) -> do
              res <- evaluate (either (Left . ("The embedding command: " <>)) Right (parseVector out))
              case res of
                -- Successful commands may intentionally start a persistent
                -- model server. Stop only the anchor shell, leaving detached
                -- background children alive.
                Right _ -> stopAnchor pid ph
                Left _ -> stopGroup pid ph
              pure res
            (_, Just code) -> do
              stopGroup pid ph
              pure (Left ("The embedding command failed (" <> T.pack (show code) <> ")."))
            (_, Nothing) -> do
              gone <- getProcessExitCode ph
              case gone of
                Just code -> pure (Left ("The embedding command failed (" <> T.pack (show code) <> ")."))
                Nothing -> do
                  stopGroup pid ph
                  pure (Left "The embedding command exited unexpectedly.")
  r <- try (timeout (embTimeout e * 1000000) go) :: IO (Either IOException (Maybe (Either Text Vector)))
  pure $ case r of
    Left ex -> Left ("The embedding command could not run: " <> T.pack (show ex))
    Right Nothing -> Left ("The embedding command took more than " <> T.pack (show (embTimeout e)) <> " seconds.")
    Right (Just result) -> result

-- | The chunks of a text that an embedder will process, capped at 'maxChunks'.
chunksFor :: Embedder -> Text -> [Text]
chunksFor e t = take maxChunks (chunkText (embMaxChars e) t)

-- | Embed pre-split chunks in order. The first failure stops the sequence.
embedChunks :: Embedder -> Role -> [Text] -> IO (Either Text [Vector])
embedChunks _ _ [] = pure (Right [])
embedChunks e role (c : cs) = do
  r <- runEmbedder e role c
  case r of
    Left why -> pure (Left why)
    Right v -> fmap (v :) <$> embedChunks e role cs

-- | The vectors of a whole memory: one for each chunk ('chunkText'), at most
-- 'maxChunks'. The first failure is the result.
embedText :: Embedder -> Role -> Text -> IO (Either Text [Vector])
embedText e role t = embedChunks e role (chunksFor e t)

-- | Best-effort vectors after a store write. All chunks and their persistence
-- share one deadline, capped at five seconds. Contention skips this optional
-- write rather than spending the deadline inside SQLite's busy handler.
-- 'embedText' and the explicit embed command keep their per-call timeout.
embedOptional :: FilePath -> Embedder -> Id -> Text -> IO ()
embedOptional path e i body = do
  start <- getMonotonicTimeNSec
  void (embedChunksSince start path e i (chunksFor e body))

-- | Best-effort vectors for pre-split chunks, with the deadline starting now.
embedChunksOptional :: FilePath -> Embedder -> Id -> [Text] -> IO ()
embedChunksOptional path e i chunks = void (embedChunksOptionalStatus path e i chunks)

-- | Like 'embedChunksOptional', returning 'True' when vectors were persisted
-- and 'False' on timeout, command failure, or SQLite contention/error.
embedChunksOptionalStatus :: FilePath -> Embedder -> Id -> [Text] -> IO Bool
embedChunksOptionalStatus path e i chunks = do
  start <- getMonotonicTimeNSec
  embedChunksSince start path e i chunks

-- | Best-effort vectors using a pre-loaded 'Config' (no config reload).
embedOptionalWith :: FilePath -> Config -> Id -> Text -> IO ()
embedOptionalWith path cfg i body =
  forM_ (embedderFromConfig cfg) $ \e -> embedOptional path e i body

-- | Load configuration within the optional operation's five-second deadline.
-- Once known, a shorter configured timeout is measured from the same start.
embedOptionalFromConfig :: FilePath -> Id -> Text -> IO ()
embedOptionalFromConfig path i body = do
  start <- getMonotonicTimeNSec
  void $ timeout (5000000 - 2 * cleanupWait) $ do
    me <- loadEmbedder
    forM_ me $ \e -> void (embedChunksSince start path e i (chunksFor e body))

embedChunksSince :: Word64 -> FilePath -> Embedder -> Id -> [Text] -> IO Bool
embedChunksSince start path e i chunks = do
  now <- getMonotonicTimeNSec
  let elapsed = fromIntegral ((now - start) `div` 1000)
      -- Configuration, all calls and persistence use the same starting time.
      -- Leave room for TERM/KILL and reaping if a command is cancelled.
      budget = min 5 (embTimeout e) * 1000000 - elapsed - 2 * cleanupWait
  if budget <= 0
    then pure False
    else do
      res <- timeout budget $ tryVectorIO $ do
        r <- embedChunks e Document chunks
        case r of
          Left _ -> pure False
          Right vs ->
            bracket (openVectorsWithWait False path) (either (const (pure ())) closeVectors) $
              either (const (pure False)) $ \s -> do
                putVectorsWithFingerprint s (embModel e) (fingerprint e) i vs
                pure True
      pure $ case res of
        Just (Right True) -> True
        _ -> False

-- The table ------------------------------------------------------------

-- | The open table of vectors.
newtype VectorStore = VectorStore Connection

-- | @\<root\>/embeddings.sqlite@.
vectorsPath :: FilePath -> FilePath
vectorsPath root = root </> "embeddings.sqlite"

-- | Open the table, and make it if the file is new. The table is
-- @chunks(id, model, chunk, dim, vec)@ with the key @(id, model, chunk)@.
-- The table of version 0.1.0.0 (@vectors@, one vector for each memory) is
-- not read and not changed here, so an older akyuu on the same store keeps
-- working. @akyuu embed --prune@ drops it.
openVectors :: FilePath -> IO (Either Text VectorStore)
openVectors = openVectorsWithWait True

openVectorsWithWait :: Bool -> FilePath -> IO (Either Text VectorStore)
openVectorsWithWait wait path =
  tryVectorIO $ bracketOnError (open path) close $ \c -> do
    -- The table holds vectors of the memory bodies, as the cache of
    -- 'Akyuu.Cache' holds their text, and SQLite makes a new database with
    -- a wider mode (0666 & ~umask) than a store object (0600). On every
    -- open, put the database back to the owner-only mode, as the cache
    -- does. An attempt that the file does not permit is skipped.
    ignoreIO (setFileMode path 0o600)
    execute_ c (if wait then "PRAGMA busy_timeout = 5000" else "PRAGMA busy_timeout = 0")
    execute_ c "PRAGMA journal_mode = WAL"
    execute_ c "PRAGMA synchronous = NORMAL"
    execute_ c "PRAGMA temp_store = MEMORY"
    execute_ c "CREATE TABLE IF NOT EXISTS chunks (id TEXT NOT NULL, model TEXT NOT NULL, chunk INTEGER NOT NULL, dim INTEGER NOT NULL, vec BLOB NOT NULL, PRIMARY KEY (id, model, chunk)) WITHOUT ROWID"
    -- The fingerprint of the embedder that made the first vectors of each key
    -- (see 'fingerprint').
    execute_ c "CREATE TABLE IF NOT EXISTS models (key TEXT PRIMARY KEY NOT NULL, fingerprint TEXT NOT NULL) WITHOUT ROWID"
    pure (VectorStore c)

closeVectors :: VectorStore -> IO ()
closeVectors (VectorStore c) = close c

-- Only expected database and filesystem failures become data. In particular,
-- an outer timeout must not be converted into an embedding failure.
tryVectorIO :: IO a -> IO (Either Text a)
tryVectorIO act = do
  r <- tryAs (\e -> T.pack (show (e :: SQLError))) (tryWith (T.pack . show) act)
  pure (either Left id r)

-- | Keep the vectors of a memory, one for each chunk. They replace the vectors
-- that the memory had for the model.
putVectors :: VectorStore -> Text -> Id -> [Vector] -> IO ()
putVectors (VectorStore c) model i vs =
  withImmediateTransaction c $ insertChunks c model i vs

-- | Store the vectors of a memory and record the embedder fingerprint atomically
-- in a single transaction.
putVectorsWithFingerprint :: VectorStore -> Text -> Text -> Id -> [Vector] -> IO ()
putVectorsWithFingerprint (VectorStore c) model fp i vs =
  withImmediateTransaction c $ do
    insertChunks c model i vs
    execute c "INSERT OR IGNORE INTO models (key, fingerprint) VALUES (?, ?)" (model, fp)

insertChunks :: Connection -> Text -> Id -> [Vector] -> IO ()
insertChunks c model i vs = do
  execute c "DELETE FROM chunks WHERE id = ? AND model = ?" (Id.render i, model)
  forM_ (zip [0 :: Int ..] vs) $ \(k, v) ->
    execute c "INSERT INTO chunks (id, model, chunk, dim, vec) VALUES (?, ?, ?, ?, ?)" (Id.render i, model, k, V.length v, encodeVector v)

-- | Remove the vectors of other models, and of memories that are not in the
-- set (GC deleted them). Returns the number of rows removed.
pruneVectors :: VectorStore -> Text -> Set Id -> IO Int
pruneVectors (VectorStore c) model live = do
  execute_ c "DROP TABLE IF EXISTS vectors"
  rows <- query_ c "SELECT DISTINCT id, model FROM chunks" :: IO [(Text, Text)]
  let gone = [(i, m) | (i, m) <- rows, m /= model || either (const True) (`Set.notMember` live) (Id.parse i)]
  withImmediateTransaction c $ forM_ gone $ \(i, m) -> execute c "DELETE FROM chunks WHERE id = ? AND model = ?" (i, m)
  execute c "DELETE FROM models WHERE key <> ?" (Only model)
  pure (length gone)

-- | The vectors of a model. A row that cannot be read is left out.
loadVectors :: VectorStore -> Text -> IO [(Id, Vector)]
loadVectors (VectorStore c) model = do
  rows <- query c "SELECT id, vec FROM chunks WHERE model = ?" (Only model) :: IO [(Text, ByteString)]
  pure (mapMaybe (\(i, b) -> (,) <$> either (const Nothing) Just (Id.parse i) <*> decodeVector b) rows)

-- | The memories that have a vector of this model.
storedIds :: VectorStore -> Text -> IO (Set Id)
storedIds (VectorStore c) model = do
  rows <- query c "SELECT DISTINCT id FROM chunks WHERE model = ? AND length(vec) % 4 = 0" (Only model) :: IO [Only Text]
  pure (Set.fromList (mapMaybe (\(Only i) -> either (const Nothing) Just (Id.parse i)) rows))

-- | Stop only the anchor shell, leaving detached background children alive.
stopAnchor :: Maybe ProcessID -> ProcessHandle -> IO ()
stopAnchor mp ph = mask_ $ do
  forM_ mp (ignoreIO . signalProcess sigKILL)
  void (timeout cleanupWait (waitForExit ph))

-- | Stop the shell and its children, even if they ignore TERM. Keep the group
-- leader unreaped until after KILL so its PID cannot be recycled before the
-- final signal is sent. The shell also gets its own signal: if its group was
-- not made, the group signal reaches nothing.
stopGroup :: Maybe ProcessID -> ProcessHandle -> IO ()
stopGroup mp ph = mask_ $ do
  forM_ mp $ \p -> do
    ignoreIO (signalProcessGroup sigTERM p)
    threadDelay cleanupWait
      `finally` (ignoreIO (signalProcessGroup sigKILL p) >> ignoreIO (signalProcess sigKILL p))
  void (timeout cleanupWait (waitForExit ph))

cleanupWait :: Int
cleanupWait = 50000

-- Poll with short exponential backoff rather than blocking in waitpid: both the
-- command deadline and the cleanup grace period must remain interruptible after
-- stdout closes, while fast exits reap in sub-millisecond time.
waitForExit :: ProcessHandle -> IO ExitCode
waitForExit ph = go 250
  where
    go delay = do
      code <- getProcessExitCode ph
      case code of
        Just c -> pure c
        Nothing -> threadDelay delay >> go (min 8000 (delay * 2))

-- | Keep the fingerprint of the embedder that writes vectors of a key, if the
-- key has none yet. The first one stays: a later embedder with another
-- fingerprint is what 'storedFingerprint' lets a caller see.
recordFingerprint :: VectorStore -> Text -> Text -> IO ()
recordFingerprint (VectorStore c) model fp =
  execute c "INSERT OR IGNORE INTO models (key, fingerprint) VALUES (?, ?)" (model, fp)

-- | The fingerprint of the embedder that made the vectors of a key, if it is
-- known. Stores from before 0.3 have none.
storedFingerprint :: VectorStore -> Text -> IO (Maybe Text)
storedFingerprint (VectorStore c) model = do
  rows <- query c "SELECT fingerprint FROM models WHERE key = ?" (Only model) :: IO [Only Text]
  pure (listToMaybe [f | Only f <- rows])
