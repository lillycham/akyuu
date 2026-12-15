{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}

-- | The settings of akyuu: a config file, the environment, and defaults.
--
-- The file is TOML, at @$AKYUU_CONFIG@, or @$XDG_CONFIG_HOME/akyuu/config.toml@,
-- or @~/.config/akyuu/config.toml@:
--
-- > root = "~/.local/share/akyuu"
-- > policy-ref = "me/policy"
-- > tiers-ref = "policy/tiers"
-- > agent = "me"
-- >
-- > [source]
-- > mcp = false
-- > roots = [{ format = "claude-code", path = "~/.claude/projects" }]
-- >
-- > [embed]
-- > profile = "nomic"
-- >
-- > [embed.profiles.nomic]
-- > command = "akyuu-embed-llama"
-- > key = "llama:nomic-v1.5-q8_0"
-- > query-prefix = "search_query: "
-- > document-prefix = "search_document: "
-- > min = 0.55
-- > timeout = 60
-- > args = { gguf = "/models/nomic-embed-text-v1.5.Q8_0.gguf" }
--
-- Every setting is optional. A variable of the environment wins over the
-- file (@AKYUU_ROOT@, @AKYUU_POLICY_REF@, @AKYUU_TIERS_REF@, @AKYUU_AGENT@,
-- @AKYUU_EMBED_PROFILE@, @AKYUU_EMBED_MIN@, @AKYUU_EMBED_TIMEOUT@,
-- @AKYUU_EMBED_MAX_CHARS@), and an option of the command line wins over both.
--
-- A profile is one way to make vectors: a command and everything that goes
-- with the model (the key of its vectors, its prefixes, its minimum
-- similarity). The keys of @args@ go to the command as variables
-- (@gguf@ becomes @AKYUU_EMBED_GGUF@); akyuu itself does not read them.
--
-- The older way still works: @AKYUU_EMBED_COMMAND@ and the other
-- @AKYUU_EMBED_*@ variables, in the environment or in the file @embed.env@,
-- make a profile named @environment@. It wins over the profiles of the file.
module Akyuu.Config
  ( -- * Settings
    Config (..),
    EmbedSettings (..),
    Source (..),
    Sourced (..),
    sourceText,
    ConfigError (..),
    describeConfigError,
    defaultConfig,
    loadConfig,
    loadConfigWithProfile,
    loadConfigWithEnv,
    withRootOption,

    -- * Pure parts
    FileConfig (..),
    Profile (..),
    parseConfigText,
    parseLegacy,
    resolve,
    resolveWithProfile,
    expandHome,
  )
where

import Akyuu.Source (Root (Root), knownFormats)
import Akyuu.Tier (defaultPolicyRef, defaultTiersRef, policyRefVar, tiersRefVar)
import Control.Applicative ((<|>))
import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Char (isAlphaNum, isSpace, toLower, toUpper)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8')
import System.Environment (getEnvironment)
import System.FilePath ((</>))
import System.IO.Error (ioeGetErrorString, isDoesNotExistError)
import Text.Read (readMaybe)
import Toml (Result (Failure, Success), Value' (Bool', Double', Integer', Text'), decode)
import Toml.Schema (FromValue (fromValue), optKey, parseTableFromValue, reqKey)

-- Types -----------------------------------------------------------------

-- | Where a setting came from.
data Source
  = -- | An option of the command line.
    FromFlag
  | -- | A variable of the environment.
    FromEnv String
  | -- | A config file (the TOML file or the older @embed.env@).
    FromFile FilePath
  | -- | Nothing set it.
    Default
  deriving (Eq, Show)

sourceText :: Source -> Text
sourceText = \case
  FromFlag -> "the command line"
  FromEnv v -> "$" <> T.pack v
  FromFile p -> T.pack p
  Default -> "the default"

-- | A setting and where it came from.
data Sourced a = Sourced {sValue :: a, sSource :: Source}
  deriving (Eq, Show)

-- | How akyuu makes vectors, with every default filled in.
data EmbedSettings = EmbedSettings
  { -- | The name of the profile (@environment@ for the older variables).
    esProfile :: Text,
    -- | Where the choice of the profile came from.
    esSource :: Source,
    -- | The command, run with @sh -c@.
    esCommand :: Text,
    -- | The key of the vectors.
    esKey :: Text,
    -- | Put before the text of a search.
    esQueryPrefix :: Text,
    -- | Put before the text of a memory.
    esDocumentPrefix :: Text,
    -- | The lowest cosine similarity that counts as near.
    esMin :: Maybe Double,
    -- | Seconds for one call, at most 3600.
    esTimeout :: Int,
    -- | The most characters of a text in one call.
    esMaxChars :: Int,
    -- | The arguments of the profile: what the command gets as
    -- @AKYUU_EMBED_*@ variables. For the fingerprint and for display.
    esArgs :: [(Text, Text)],
    -- | The whole environment of the command.
    esCommandEnv :: [(String, String)]
  }
  deriving (Eq, Show)

-- | All the settings.
data Config = Config
  { -- | The config file that was read, if one was.
    cfgFile :: Maybe FilePath,
    -- | The root of the store. There is no default: a wrong guess would
    -- make a new, empty store in a place that the person did not choose.
    cfgRoot :: Maybe (Sourced FilePath),
    cfgPolicyRef :: Sourced Text,
    cfgTiersRef :: Sourced Text,
    cfgAgent :: Sourced Text,
    -- | Show related topics when a topic is recalled ("Akyuu.Related").
    cfgRelated :: Sourced Bool,
    -- | Namespaces whose topics are parallel instances of one kind
    -- ('Akyuu.Related.cfgParallel'), without a trailing slash.
    cfgParallel :: Sourced [Text],
    -- | The folders that hold agent transcripts, for provenance
    -- ("Akyuu.Source"). Empty by default: akyuu does not guess where a
    -- person keeps them.
    cfgSourceRoots :: Sourced [Root],
    -- | Whether the MCP server offers @source_show@. Off by default, because
    -- it hands text from the transcripts of one agent to another.
    cfgSourceMcp :: Sourced Bool,
    -- | 'Nothing' when search by meaning is off.
    cfgEmbed :: Maybe EmbedSettings,
    -- | Things to tell the person: unknown keys, values that were left out,
    -- an old file.
    cfgNotes :: [Text]
  }
  deriving (Eq, Show)

-- | A config that cannot be used.
data ConfigError
  = -- | The file is not UTF-8, or cannot be read.
    ConfigUnreadable FilePath Text
  | -- | The file is not valid TOML, or a value has the wrong type.
    ConfigInvalid FilePath [Text]
  | -- | A profile was asked for that the file does not have.
    UnknownProfile Text Source [Text]
  deriving (Eq, Show)

describeConfigError :: ConfigError -> Text
describeConfigError = \case
  ConfigUnreadable p why -> "The config file " <> T.pack p <> " cannot be read: " <> why
  ConfigInvalid p errs -> "The config file " <> T.pack p <> " is not valid: " <> T.intercalate "; " errs
  UnknownProfile n src known ->
    "There is no embedding profile named "
      <> n
      <> " (from "
      <> sourceText src
      <> "). "
      <> if null known then "The config file has no profiles." else "The profiles are: " <> T.intercalate ", " known <> "."

-- The file ---------------------------------------------------------------

-- | What the TOML file says. Every field is optional.
data FileConfig = FileConfig
  { fcRoot :: Maybe Text,
    fcPolicyRef :: Maybe Text,
    fcTiersRef :: Maybe Text,
    fcAgent :: Maybe Text,
    fcRelated :: Maybe Bool,
    fcParallel :: Maybe [Text],
    fcSourceRoots :: Maybe [(Text, Text)],
    fcSourceMcp :: Maybe Bool,
    fcProfile :: Maybe Text,
    fcProfiles :: Map Text Profile
  }
  deriving (Eq, Show)

-- | One table of @[embed.profiles]@.
data Profile = Profile
  { prCommand :: Text,
    prKey :: Text,
    prQueryPrefix :: Text,
    prDocumentPrefix :: Text,
    prMin :: Maybe Double,
    prTimeout :: Maybe Int,
    prMaxChars :: Maybe Int,
    prArgs :: Map Text Text
  }
  deriving (Eq, Show)

-- | The @[topic]@ table.
data TopicTable = TopicTable (Maybe Bool) (Maybe [Text])

-- | The @[embed]@ table.
data EmbedTable = EmbedTable (Maybe Text) (Map Text Profile)

-- | The @[source]@ table: the flag for the MCP tool, and the roots.
data SourceTable = SourceTable (Maybe Bool) (Maybe [RootEntry])

-- | One item of @source.roots@: a format and a path, as written.
data RootEntry = RootEntry Text Text

-- | A value of @args@: a string, a number or a boolean, as text.
newtype Arg = Arg Text

instance FromValue FileConfig where
  fromValue = parseTableFromValue $ do
    root <- optKey "root"
    policy <- optKey "policy-ref"
    tiers <- optKey "tiers-ref"
    agent <- optKey "agent"
    TopicTable related parallel <- fromMaybe (TopicTable Nothing Nothing) <$> optKey "topic"
    EmbedTable profile profiles <- fromMaybe (EmbedTable Nothing Map.empty) <$> optKey "embed"
    SourceTable sourceMcp sourceRoots <- fromMaybe (SourceTable Nothing Nothing) <$> optKey "source"
    pure
      ( FileConfig
          root
          policy
          tiers
          agent
          related
          parallel
          (map (\(RootEntry f p) -> (f, p)) <$> sourceRoots)
          sourceMcp
          profile
          profiles
      )

instance FromValue TopicTable where
  fromValue = parseTableFromValue (TopicTable <$> optKey "related" <*> optKey "parallel")

instance FromValue SourceTable where
  fromValue = parseTableFromValue (SourceTable <$> optKey "mcp" <*> optKey "roots")

instance FromValue RootEntry where
  fromValue = parseTableFromValue (RootEntry <$> reqKey "format" <*> reqKey "path")

instance FromValue EmbedTable where
  fromValue = parseTableFromValue (EmbedTable <$> optKey "profile" <*> (fromMaybe Map.empty <$> optKey "profiles"))

instance FromValue Profile where
  fromValue =
    parseTableFromValue $
      Profile
        <$> reqKey "command"
        <*> reqKey "key"
        <*> (fromMaybe "" <$> optKey "query-prefix")
        <*> (fromMaybe "" <$> optKey "document-prefix")
        <*> optKey "min"
        <*> optKey "timeout"
        <*> optKey "max-chars"
        <*> (maybe Map.empty (Map.map (\(Arg a) -> a)) <$> optKey "args")

instance FromValue Arg where
  fromValue = \case
    Text' _ t -> pure (Arg t)
    Integer' _ n -> pure (Arg (T.pack (show n)))
    Double' _ d -> pure (Arg (T.pack (show d)))
    Bool' _ b -> pure (Arg (if b then "true" else "false"))
    _ -> fail "an argument must be a string, a number or a boolean"

-- | Read the text of a TOML file: the settings and the warnings (unknown
-- keys), or the errors. The checks of the values (a timeout above 0, a
-- minimum from -1 to 1) are here too. This function is pure.
parseConfigText :: Text -> Either [Text] (FileConfig, [Text])
parseConfigText t = case decode t of
  Failure es -> Left (map T.pack es)
  Success ws fc -> case concatMap check (Map.toList (fcProfiles fc)) <> concatMap checkRoot (zip [1 :: Int ..] (fromMaybe [] (fcSourceRoots fc))) of
    [] -> Right (fc, map T.pack ws)
    es -> Left es
  where
    checkRoot (i, (format, path)) =
      [ "source.roots[" <> T.pack (show i) <> "].format must be one of: " <> T.intercalate ", " knownFormats
      | format `notElem` knownFormats
      ]
        <> ["source.roots[" <> T.pack (show i) <> "].path must not be empty" | T.null (T.strip path)]
    check (n, p) =
      [ "embed.profiles." <> n <> ".min must be from -1 to 1"
      | Just m <- [prMin p],
        not (m >= -1 && m <= 1)
      ]
        <> ["embed.profiles." <> n <> ".timeout must be at least 1" | Just s <- [prTimeout p], s < 1]
        <> ["embed.profiles." <> n <> ".max-chars must be at least 1" | Just s <- [prMaxChars p], s < 1]
        <> ["embed.profiles." <> n <> ".command must not be empty" | T.null (T.strip (prCommand p))]
        <> ["embed.profiles." <> n <> ".key must not be empty" | T.null (T.strip (prKey p))]
        <> [ "embed.profiles." <> n <> ".args." <> k <> " would be " <> T.pack (argVar k) <> ", which akyuu sets itself"
           | k <- Map.keys (prArgs p),
             argVar k `elem` controlVars
           ]
        <> [ "embed.profiles." <> n <> ".args." <> T.intercalate " and " ks <> " both become " <> T.pack var
           | (var, ks) <- Map.toList (Map.fromListWith (flip (<>)) [(argVar k, [k]) | k <- Map.keys (prArgs p)]),
             length ks > 1
           ]

-- | Read the older @embed.env@: lines of @NAME=value@. The value is
-- everything after the first @=@ (spaces stay). A line that starts with @#@ is
-- a comment, a line may start with @export@ and end with a carriage return,
-- and a value in matching quotes loses them. Nothing else is interpreted.
-- This function is pure.
parseLegacy :: Text -> [(String, String)]
parseLegacy = mapMaybe entry . T.lines
  where
    entry raw
      | T.null (T.strip l) || "#" `T.isPrefixOf` T.stripStart l = Nothing
      | otherwise = case T.breakOn "=" (dropExport (T.stripStart l)) of
          (k, v) | not (T.null v) && not (T.null (T.strip k)) -> Just (T.unpack (T.strip k), T.unpack (unquote (T.drop 1 v)))
          _ -> Nothing
      where
        l = fromMaybe raw (T.stripSuffix "\r" raw)
    dropExport x = maybe x T.stripStart (T.stripPrefix "export " x)
    unquote v
      | T.length v >= 2, T.head v == T.last v, T.head v `elem` ['"', '\''] = T.init (T.tail v)
      | otherwise = v

-- Loading ------------------------------------------------------------------

-- | The files that were found.
data Found = Found
  { foundToml :: Maybe (FilePath, Text),
    foundLegacy :: Maybe (FilePath, Text),
    foundNotes :: [Text]
  }

nonEmpty :: [(String, String)] -> String -> Maybe String
nonEmpty env k = case lookup k env of
  Just v | not (null v) -> Just v
  _ -> Nothing

-- | Find the config file. @$AKYUU_CONFIG@ names one file: TOML if its name
-- ends in @.toml@, else the older format. Without it, the directory is
-- @$XDG_CONFIG_HOME/akyuu@ or @~/.config/akyuu@, and @config.toml@ goes
-- before @embed.env@. A file that is missing is no file.
findFiles :: [(String, String)] -> IO (Either ConfigError Found)
findFiles env = case nonEmpty env "AKYUU_CONFIG" of
  Just p
    | ".toml" `isSuffixOf` p -> fmap (\t -> Found ((,) p <$> t) Nothing []) <$> readText p
    | otherwise -> fmap (\t -> Found Nothing ((,) p <$> t) (maybe [] (const [old p]) t)) <$> readText p
  Nothing -> case dir of
    Nothing -> pure (Right (Found Nothing Nothing []))
    Just d -> do
      let tomlPath = d </> "config.toml"
          envPath = d </> "embed.env"
      rt <- readText tomlPath
      rl <- readText envPath
      pure $ do
        t <- rt
        l <- rl
        pure $ case (t, l) of
          (Just tt, Just _) -> Found (Just (tomlPath, tt)) Nothing [T.pack envPath <> " is not read, because " <> T.pack tomlPath <> " is there. Remove it."]
          (Just tt, Nothing) -> Found (Just (tomlPath, tt)) Nothing []
          (Nothing, Just lt) -> Found Nothing (Just (envPath, lt)) [old envPath]
          (Nothing, Nothing) -> Found Nothing Nothing []
  where
    dir =
      ((</> "akyuu") <$> nonEmpty env "XDG_CONFIG_HOME")
        <|> ((\h -> h </> ".config" </> "akyuu") <$> nonEmpty env "HOME")
    old p = T.pack p <> " is the older format. Move its settings to config.toml (see akyuu(1)), and remove it."
    -- A file that is not there is no file. A file that is there but cannot be
    -- read is an error: its settings must not vanish without a word.
    readText p = do
      r <- try (BS.readFile p) :: IO (Either IOException BS.ByteString)
      pure $ case r of
        Left e
          | isDoesNotExistError e -> Right Nothing
          | otherwise -> Left (ConfigUnreadable p (T.pack (ioeGetErrorString e)))
        Right bs -> either (const (Left (ConfigUnreadable p "it is not UTF-8"))) (Right . Just) (decodeUtf8' bs)

-- | Read the config file and the environment.
loadConfig :: IO (Either ConfigError Config)
loadConfig = loadConfigWithProfile Nothing

-- | Read the config file and the environment, with an optional profile name
-- from @--embed-profile@.
loadConfigWithProfile :: Maybe Text -> IO (Either ConfigError Config)
loadConfigWithProfile profile = getEnvironment >>= loadConfigWithEnv profile

-- | Read the config file using an explicit environment list rather than the
-- process environment.
loadConfigWithEnv :: Maybe Text -> [(String, String)] -> IO (Either ConfigError Config)
loadConfigWithEnv profile env = do
  found <- findFiles env
  pure $ do
    f <- found
    file <- case foundToml f of
      Nothing -> Right Nothing
      Just (p, t) -> either (Left . ConfigInvalid p) (\(fc, ws) -> Right (Just (p, fc, ws))) (parseConfigText t)
    let legacy = (\(p, t) -> (p, parseLegacy t)) <$> foundLegacy f
    c <- resolveWithProfile profile env ((\(p, fc, _) -> (p, fc)) <$> file) legacy
    pure c {cfgNotes = foundNotes f <> maybe [] (\(p, _, ws) -> map ((T.pack p <> ": ") <>) ws) file <> cfgNotes c}

-- | Default settings with no environment variables and no config file.
defaultConfig :: Config
defaultConfig = either (error . T.unpack . describeConfigError) id (resolve [] Nothing Nothing)

-- | Put the @--root@ option over the root of the config.
withRootOption :: Maybe FilePath -> Config -> Config
withRootOption Nothing c = c
withRootOption (Just r) c
  | null r = c
  | otherwise = c {cfgRoot = Just (Sourced r FromFlag)}

-- | Put the settings together: the environment, then the TOML file, then the
-- older file, then the defaults. This function is pure.
resolve :: [(String, String)] -> Maybe (FilePath, FileConfig) -> Maybe (FilePath, [(String, String)]) -> Either ConfigError Config
resolve = resolveWithProfile Nothing

-- | Like 'resolve', with an optional profile override from @--embed-profile@.
resolveWithProfile :: Maybe Text -> [(String, String)] -> Maybe (FilePath, FileConfig) -> Maybe (FilePath, [(String, String)]) -> Either ConfigError Config
resolveWithProfile flagProfile env file legacy = do
  embed <- embedFrom
  pure
    Config
      { cfgFile = (fst <$> file) <|> (fst <$> legacy),
        cfgRoot =
          (sourced "AKYUU_ROOT" <$> nonEmpty env "AKYUU_ROOT")
            <|> (file >>= \(p, fc) -> (\r -> Sourced (expandHome home (T.unpack (T.strip r))) (FromFile p)) <$> nonBlank (fcRoot fc)),
        cfgPolicyRef = textSetting policyRefVar fcPolicyRef defaultPolicyRef,
        cfgTiersRef = textSetting tiersRefVar fcTiersRef defaultTiersRef,
        cfgAgent = textSetting "AKYUU_AGENT" fcAgent "agent",
        cfgRelated = relatedSetting,
        cfgParallel = parallelSetting,
        cfgSourceRoots = sourceRootsSetting,
        cfgSourceMcp = sourceMcpSetting,
        cfgEmbed = embed,
        cfgNotes = numberNotes <> relatedNotes
      }
  where
    home = nonEmpty env "HOME"
    sourced k v = Sourced v (FromEnv k)
    fileValue get = file >>= \(p, fc) -> (\v -> Sourced v (FromFile p)) <$> nonBlank (get fc)
    nonBlank m = m >>= \v -> if T.null (T.strip v) then Nothing else Just v
    textSetting var get def =
      fromMaybe (Sourced def Default) $
        (sourced var . T.pack <$> nonEmpty env var) <|> fileValue get

    -- The settings of related topics. A value of the environment that is not
    -- a truth value is left out, and the notes say so.
    relatedVar = nonEmpty env "AKYUU_TOPIC_RELATED"
    relatedSetting =
      fromMaybe (Sourced True Default) $
        ((\b -> Sourced b (FromEnv "AKYUU_TOPIC_RELATED")) <$> (relatedVar >>= truth))
          <|> (file >>= \(p, fc) -> (\b -> Sourced b (FromFile p)) <$> fcRelated fc)
    relatedNotes =
      [ "$AKYUU_TOPIC_RELATED is not true or false, so it is left out: " <> T.pack v
      | Just v <- [relatedVar],
        Nothing <- [truth v]
      ]
    truth v = case map toLower v of
      s | s `elem` ["true", "1", "yes", "on"] -> Just True
      s | s `elem` ["false", "0", "no", "off"] -> Just False
      _ -> Nothing
    parallelSetting =
      fromMaybe (Sourced [] Default) $
        ((\v -> Sourced (namespaces (T.splitOn "," (T.pack v))) (FromEnv "AKYUU_TOPIC_PARALLEL")) <$> nonEmpty env "AKYUU_TOPIC_PARALLEL")
          <|> (file >>= \(p, fc) -> (\v -> Sourced (namespaces v) (FromFile p)) <$> fcParallel fc)
    namespaces = filter (not . T.null) . map (T.dropWhileEnd (== '/') . T.strip)

    -- The settings of provenance. Both come from the file only: the roots are
    -- a list, and a flag that opens transcripts to other agents belongs in a
    -- file that a person can read, not in an environment.
    sourceRootsSetting =
      fromMaybe (Sourced [] Default) $
        file >>= \(p, fc) ->
          (\rs -> Sourced [Root f (expandHome home (T.unpack (T.strip path))) | (f, path) <- rs] (FromFile p)) <$> fcSourceRoots fc
    sourceMcpSetting =
      fromMaybe (Sourced False Default) $
        file >>= \(p, fc) -> (\b -> Sourced b (FromFile p)) <$> fcSourceMcp fc

    -- The variables of the older way: the environment, with embed.env under
    -- it. A variable of the environment wins.
    envKeys = Set.fromList (map fst env)
    legacyVars = maybe [] (\(p, kvs) -> [(k, (v, FromFile p)) | (k, v) <- kvs, k `Set.notMember` envKeys]) legacy
    embedVars = [(k, (v, FromEnv k)) | (k, v) <- env] <> legacyVars
    embedVar k = case lookup k embedVars of
      Just (v, s) | not (null v) -> Just (v, s)
      _ -> Nothing

    -- Numbers that override a profile. A value that is not a number is left
    -- out, and the notes say so.
    positive k = embedVar k >>= positiveNumber . fst
    minVar = embedVar "AKYUU_EMBED_MIN" >>= similarity . fst
    numberNotes =
      [ "$" <> T.pack k <> " is not a number in range, so it is left out: " <> T.pack v
      | (k, valid) <-
          [ ("AKYUU_EMBED_TIMEOUT", maybe False (const True) . positiveNumber),
            ("AKYUU_EMBED_MAX_CHARS", maybe False (const True) . positiveNumber),
            ("AKYUU_EMBED_MIN", maybe False (const True) . similarity)
          ],
        Just (v, _) <- [embedVar k],
        not (valid v)
      ]
    positiveNumber v = readMaybe v >>= \n -> if n > 0 then Just (n :: Int) else Nothing
    similarity v = readMaybe v >>= \m -> if m >= -1 && m <= 1 then Just (m :: Double) else Nothing

    embedFrom = case embedVar "AKYUU_EMBED_COMMAND" of
      Just (cmd, src) | not (all isSpace cmd) -> Right (Just (environmentProfile cmd src embedVars positive minVar))
      _ -> fromProfiles
    fromProfiles =
      let profiles = maybe Map.empty (fcProfiles . snd) file
          wanted =
            ((\n -> (n, FromFlag)) <$> nonBlank flagProfile)
              <|> ((\v -> (T.pack v, FromEnv "AKYUU_EMBED_PROFILE")) <$> nonEmpty env "AKYUU_EMBED_PROFILE")
              <|> (file >>= \(p, fc) -> (\n -> (n, FromFile p)) <$> nonBlank (fcProfile fc))
              <|> case (file, Map.toList profiles) of
                (Just (p, _), [(n, _)]) -> Just (n, FromFile p)
                _ -> Nothing
       in case wanted of
            Nothing
              | Map.null profiles -> Right Nothing
              | otherwise -> Left (ConfigInvalid (maybe "" fst file) ["embed.profile must name one of the profiles: " <> T.intercalate ", " (Map.keys profiles)])
            Just (n, src) -> case Map.lookup n profiles of
              Nothing -> Left (UnknownProfile n src (Map.keys profiles))
              Just pr -> Right (Just (fromProfile n src pr))
    fromProfile n src pr =
      EmbedSettings
        { esProfile = n,
          esSource = src,
          esCommand = prCommand pr,
          esKey = prKey pr,
          esQueryPrefix = prQueryPrefix pr,
          esDocumentPrefix = prDocumentPrefix pr,
          esMin = minVar <|> prMin pr,
          esTimeout = min 3600 (fromMaybe 10 (positive "AKYUU_EMBED_TIMEOUT" <|> prTimeout pr)),
          esMaxChars = fromMaybe 4000 (positive "AKYUU_EMBED_MAX_CHARS" <|> prMaxChars pr),
          esArgs = Map.toList (prArgs pr),
          esCommandEnv = [(k, v) | (k, v) <- env, k `Set.notMember` argVarKeys] <> argVars
        }
      where
        argVars = [(argVar k, T.unpack v) | (k, v) <- Map.toList (prArgs pr)]
        argVarKeys = Set.fromList (map fst argVars)

-- | The profile of the older variables: @AKYUU_EMBED_COMMAND@ and the rest,
-- from the environment and @embed.env@. The command gets them all, as before.
-- This function is pure.
environmentProfile ::
  String ->
  Source ->
  [(String, (String, Source))] ->
  (String -> Maybe Int) ->
  Maybe Double ->
  EmbedSettings
environmentProfile cmd src vars positive minVar =
  EmbedSettings
    { esProfile = "environment",
      esSource = src,
      esCommand = T.pack cmd,
      esKey = maybe (T.pack cmd) T.pack (get "AKYUU_EMBED_MODEL"),
      esQueryPrefix = maybe "" T.pack (get "AKYUU_EMBED_QUERY_PREFIX"),
      esDocumentPrefix = maybe "" T.pack (get "AKYUU_EMBED_DOCUMENT_PREFIX"),
      esMin = minVar,
      esTimeout = min 3600 (fromMaybe 10 (positive "AKYUU_EMBED_TIMEOUT")),
      esMaxChars = fromMaybe 4000 (positive "AKYUU_EMBED_MAX_CHARS"),
      esArgs = [(T.pack k, T.pack v) | (k, (v, _)) <- vars, "AKYUU_EMBED_" `isPrefixOf` k, k `notElem` control],
      esCommandEnv = [(k, v) | (k, (v, _)) <- vars]
    }
  where
    get k = case lookup k vars of
      Just (v, _) | not (null v) -> Just v
      _ -> Nothing
    -- The older list, unchanged: the args of this profile make its
    -- fingerprint, and a new list would change the fingerprint of old vectors.
    control = ["AKYUU_EMBED_COMMAND", "AKYUU_EMBED_MODEL", "AKYUU_EMBED_MIN", "AKYUU_EMBED_TIMEOUT", "AKYUU_EMBED_MAX_CHARS", "AKYUU_EMBED_ROLE", "AKYUU_EMBED_PROFILE"]

-- | The variables that akyuu reads or sets itself. An argument of a profile
-- must not have one of these names.
controlVars :: [String]
controlVars =
  [ "AKYUU_EMBED_COMMAND",
    "AKYUU_EMBED_MODEL",
    "AKYUU_EMBED_MIN",
    "AKYUU_EMBED_TIMEOUT",
    "AKYUU_EMBED_MAX_CHARS",
    "AKYUU_EMBED_ROLE",
    "AKYUU_EMBED_PROFILE",
    "AKYUU_EMBED_QUERY_PREFIX",
    "AKYUU_EMBED_DOCUMENT_PREFIX"
  ]

-- | The variable of an argument: @gguf@ is @AKYUU_EMBED_GGUF@, and
-- @api-model@ is @AKYUU_EMBED_API_MODEL@.
argVar :: Text -> String
argVar k = "AKYUU_EMBED_" <> map (\c -> if isAlphaNum c then toUpper c else '_') (T.unpack k)

-- | Expand a leading @~/@ with the home directory. This function is pure.
expandHome :: Maybe FilePath -> FilePath -> FilePath
expandHome (Just h) ('~' : '/' : rest) = h </> rest
expandHome (Just h) "~" = h
expandHome _ p = p
