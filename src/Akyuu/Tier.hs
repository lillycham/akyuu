{-# LANGUAGE OverloadedStrings #-}

-- | Tiers: named sets of refs that a session reads at the start.
--
-- A tier says "these memories are always wanted". The profile of the person
-- and the policy of the store are in one, so no memory needs a link to them,
-- and a session can get all of them in one call (@context@).
--
-- The tiers are written in a manifest. The manifest is a memory in the store,
-- under a ref, so that an agent can read it and change it with the normal
-- tools, and so that it has a history like any memory. This module is pure:
-- it reads the text of a manifest.
--
-- The format of the manifest is one line for each group of refs:
--
-- > # A comment.
-- > always: me/profile me/preferences policy/memory
-- > background: me/values, me/reading
--
-- A line is a tier name, a colon, and ref names that white space or commas
-- separate. A tier can have more than one line. A ref that appears twice in a
-- tier counts once, at its first place. Blank lines and lines that start
-- with @#@ are skipped.
--
-- Two more kinds of line say where a session is. The part before the colon
-- is the word @at@ or @log@ and a directory. A directory may start with
-- @~@, and it matches itself and the directories below it.
--
-- > at ~/code/garden-app: me/projects/garden-app
-- > log ~/code/garden-app: me/log/garden-app
-- > log *: me/log
--
-- An @at@ line adds refs to the context of a session that works in that
-- directory. A @log@ line names the log that a note goes to. The most
-- specific @log@ line wins, and @*@ matches every directory.
module Akyuu.Tier
  ( Manifest,
    TierError (..),
    describeTierError,
    ExpandError (..),
    describeExpandError,
    Place (..),
    parseManifest,
    expand,
    tierNames,
    tierRefs,
    placeRefs,
    placeLog,
    logRefs,
    placeLines,
    defaultPolicyRef,
    defaultTiersRef,
    defaultTier,
    policyRefVar,
    tiersRefVar,
  )
where

import Akyuu.Refs (Name, NameError, mkName)
import Data.Bifunctor (first)
import Data.Char (isSpace)
import Data.Containers.ListUtils (nubOrd)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T

-- | The ref of the policy of a store (how the store is used for memory),
-- when no option and no variable ('policyRefVar') names another.
-- @akyuu init@ writes it, and the MCP server tells a client to read it first.
defaultPolicyRef :: Text
defaultPolicyRef = "policy/memory"

-- | The ref of the manifest of the tiers, when no option and no variable
-- ('tiersRefVar') names another.
defaultTiersRef :: Text
defaultTiersRef = "policy/tiers"

-- | The tier that @context@ reads when no tier is given.
defaultTier :: Text
defaultTier = "always"

-- | The environment variables that name other refs for the policy and the
-- manifest. An empty value is no value.
policyRefVar, tiersRefVar :: String
policyRefVar = "AKYUU_POLICY_REF"
tiersRefVar = "AKYUU_TIERS_REF"

-- | The tiers of a store, with the refs of each one in order.
data Manifest = Manifest
  { manTiers :: Map Text [Name],
    -- | The directory of each @at@ line, as written, with its refs.
    manAt :: [(Text, [Name])],
    -- | The directory of each @log@ line, as written, with its ref.
    manLog :: [(Text, Name)]
  }
  deriving (Eq, Show)

-- | Where a session works: the home directory of the person, to read @~@,
-- and the current directory.
data Place = Place
  { placeHome :: Text,
    placeDir :: Text
  }
  deriving (Eq, Show)

-- | One line of a manifest.
data Line
  = Tier Text [Name]
  | At Text [Name]
  | Log Text Name

-- | Why 'parseManifest' refuses a manifest. Each case has the number of the
-- line, counted from 1.
data TierError
  = -- | A line has no colon.
    NoColon Int Text
  | -- | The tier name before the colon is empty, or has white space.
    BadTierName Int Text
  | -- | A @log@ line does not name exactly one ref.
    BadLogRefs Int Text
  | -- | A ref name is not valid.
    BadTierRef Int Text NameError
  deriving (Eq, Show)

-- | Read a manifest. The first problem is the result.
parseManifest :: Text -> Either TierError Manifest
parseManifest t = build . concat <$> traverse line (zip [1 ..] (T.lines t))
  where
    build ls =
      Manifest
        { manTiers = Map.map nubOrd (Map.fromListWith (flip (<>)) [(n, rs) | Tier n rs <- ls]),
          manAt = [(d, rs) | At d rs <- ls],
          manLog = [(d, r) | Log d r <- ls]
        }
    line (n, raw)
      | T.null s || "#" `T.isPrefixOf` s = Right []
      | otherwise = case T.breakOn ":" s of
          (_, rest) | T.null rest -> Left (NoColon n s)
          (name, rest)
            | T.null (T.strip name) -> Left (BadTierName n name)
            | Just d <- directive "at" name -> do
                refs <- traverse (\r -> first (BadTierRef n r) (mkName r)) (words' (T.drop 1 rest))
                Right [At d refs]
            | Just d <- directive "log" name -> do
                refs <- traverse (\r -> first (BadTierRef n r) (mkName r)) (words' (T.drop 1 rest))
                case refs of
                  [r] -> Right [Log d r]
                  _ -> Left (BadLogRefs n name)
            | T.any isSpace (T.strip name) -> Left (BadTierName n name)
            | otherwise -> do
                refs <- traverse (\r -> first (BadTierRef n r) (mkName r)) (words' (T.drop 1 rest))
                Right [Tier (T.strip name) refs]
      where
        s = T.strip raw
    -- "at DIR": the keyword, white space, then a directory.
    directive kw name = case T.words (T.strip name) of
      (w : _) | w == kw, let d = T.strip (T.drop (T.length kw) (T.strip name)), not (T.null d) -> Just d
      _ -> Nothing
    words' = filter (not . T.null) . T.split (\c -> isSpace c || c == ',')

-- | The names of the tiers, sorted.
tierNames :: Manifest -> [Text]
tierNames = Map.keys . manTiers

-- | How many @at@ lines and @log@ lines the manifest has.
placeLines :: Manifest -> (Int, Int)
placeLines m = (length (manAt m), length (manLog m))

-- | The refs of a tier, in order. 'Nothing' if the manifest has no such tier.
tierRefs :: Text -> Manifest -> Maybe [Name]
tierRefs n = Map.lookup n . manTiers

-- | Normalise a directory path from a manifest line against the place's home.
normaliseDir :: Place -> Text -> Text
normaliseDir p d = T.dropWhileEnd (== '/') (expandTilde d)
  where
    home = T.dropWhileEnd (== '/') (placeHome p)
    expandTilde x = case T.stripPrefix "~" x of
      Just rest | T.null rest || "/" `T.isPrefixOf` rest -> home <> rest
      _ -> x

-- | Does a directory that a line names contain the place? The directory
-- and the place are the same, or the place is below it. @*@ contains all.
contains :: Place -> Text -> Bool
contains p d
  | d == "*" = True
  | otherwise = here == dir || (dir <> "/") `T.isPrefixOf` here
  where
    dir = normaliseDir p d
    here = T.dropWhileEnd (== '/') (placeDir p)

-- | The refs of the @at@ lines that contain the place, in the order of the
-- manifest, with a ref once.
placeRefs :: Place -> Manifest -> [Name]
placeRefs p m = nubOrd (concat [rs | (d, rs) <- manAt m, contains p d])

-- | The refs that the @log@ lines name, each once, in the order of the
-- manifest.
logRefs :: Manifest -> [Name]
logRefs = nubOrd . map snd . manLog

-- | The ref of the @log@ line that contains the place and names the longest
-- directory. 'Nothing' if no line contains it.
placeLog :: Place -> Manifest -> Maybe Name
placeLog p m = case [(specific d, r) | (d, r) <- manLog m, contains p d] of
  [] -> Nothing
  xs -> Just (snd (foldl1 (\a b -> if fst b >= fst a then b else a) xs))
  where
    specific d = if d == "*" then 0 else T.length (normaliseDir p d) + 1 :: Int

-- | Why 'expand' could not expand a tier.
data ExpandError
  = -- | The manifest has no tier with this name. The list holds the available
    -- tier names, sorted.
    UnknownTier Text [Text]
  deriving (Eq, Show)

-- | Expand a tier, the directory lines for a place, and extra refs into a
-- deduplicated list of ref names in order. This function is pure.
expand :: Manifest -> Text -> Maybe Place -> [Name] -> Either ExpandError [Name]
expand m tier place extra = case tierRefs tier m of
  Nothing -> Left (UnknownTier tier (tierNames m))
  Just rs -> Right (nubOrd (rs <> maybe [] (`placeRefs` m) place <> extra))

-- | The text of a 'TierError', for a person.
describeTierError :: TierError -> Text
describeTierError e = case e of
  NoColon n l -> "The manifest has no ':' on line " <> T.pack (show n) <> ": '" <> l <> "'."
  BadTierName n l -> "The manifest has a bad tier name on line " <> T.pack (show n) <> ": '" <> l <> "'."
  BadLogRefs n l -> "The manifest log line " <> T.pack (show n) <> " must name exactly one ref: '" <> l <> "'."
  BadTierRef n r _ -> "The manifest has a bad ref name on line " <> T.pack (show n) <> ": '" <> r <> "'."

-- | The text of an 'ExpandError', for a person.
describeExpandError :: ExpandError -> Text
describeExpandError (UnknownTier tier available) =
  "There is no tier '" <> tier <> "' in the manifest. It has: " <> T.intercalate ", " available <> "."
