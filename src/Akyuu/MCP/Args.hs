-- | The arguments of a tool call: how a tool reads and checks them, and the
-- JSON schemas that describe them. A wrong argument gives 'BadArguments' with a
-- text for the model. This module is pure.
module Akyuu.MCP.Args
  ( CallError (..),
    Args,
    idSchema,
    idsSchema,
    stringSchema,
    refSchema,
    refsSchema,
    intSchema,
    boolSchema,
    replacementsSchema,
    objectSchema,
    argError,
    optional',
    required,
    hasPresent,
    asText,
    asInt,
    asDouble,
    asBool,
    asObject,
    asList,
    check,
    fieldArg,
    agentArg,
    atLeast,
    enumArg,
    replacement,
    parseId,
    parseName,
    idSpec,
    idArg,
    optIdArg,
    fullIdArg,
    refArg,
    Draft (..),
    finish,
    memoryProps,
    edgesArg,
    aboutRefsArg,
    memoryArg,
    plainEdges,
    supersedingEdges,
  )
where

import Akyuu.Amend qualified as Amend
import Akyuu.Error (AkyuuError (BadId, BadName), describe, fromBuild)
import Akyuu.Graph (Edge (Edge), EdgeType (About, DerivedFrom, Refines, Supersedes))
import Akyuu.Id (Id)
import Akyuu.Id qualified as Id
import Akyuu.NewMemory (NewMemory (NewMemory, newAboutRefs, newAgent, newBody, newEdges, newKind), checkField)
import Akyuu.Ops (IdSpec (Full, Prefix))
import Akyuu.Refs (Name, mkName)
import Data.Aeson (Value (Array, Bool, Null, Number, Object, String), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as K
import Data.Aeson.KeyMap (KeyMap)
import Data.Aeson.KeyMap qualified as KM
import Data.Bifunctor (first)
import Data.Maybe (fromMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

-- Errors ----------------------------------------------------------------

-- | Why a tool call could not start.
data CallError
  = -- | No tool has this name. This is a protocol error.
    UnknownTool Text
  | -- | The arguments are wrong. This is a tool error, so that the model can
    -- see the text and try again.
    BadArguments Text
  deriving (Eq, Show)

type Args = KeyMap Value

-- Schemas --------------------------------------------------------------

-- | The JSON schema of a string that is an 'Id'.
idSchema :: Text -> Value
idSchema d = object ["type" .= ("string" :: Text), "description" .= (d <> " A whole id, or the first 8 or more hex digits of one that no other memory shares.")]

-- | The JSON schema of a list of 'Id' values.
idsSchema :: Text -> Value
idsSchema d = object ["type" .= ("array" :: Text), "items" .= idSchema "A memory id.", "description" .= d]

stringSchema :: Text -> Value
stringSchema d = object ["type" .= ("string" :: Text), "description" .= d]

refSchema :: Value
refSchema = stringSchema "A ref name, such as me/notes: parts of a-z, 0-9, '-', '_' and '.', joined with '/'."

-- | The schema of a list of ref names.
refsSchema :: Text -> Value
refsSchema d = object ["type" .= ("array" :: Text), "items" .= refSchema, "description" .= d]

-- | The schema of a whole number, with its lowest value.
intSchema :: Int -> [(K.Key, Value)] -> Value
intSchema lower more = object (["type" .= ("integer" :: Text), "minimum" .= lower] <> more)

-- | The schema of a flag.
boolSchema :: [(K.Key, Value)] -> Value
boolSchema more = object (["type" .= ("boolean" :: Text), "default" .= False] <> more)

-- | The schema of the replacements of @amend@ and @revise@.
replacementsSchema :: Value
replacementsSchema =
  object
    [ "type" .= ("array" :: Text),
      "items" .= objectSchema [("from", stringSchema "The text to replace. It must occur exactly once."), ("to", stringSchema "The text to put in its place. It can be empty.")] ["from", "to"],
      "description" .= ("The replacements, applied in order." :: Text)
    ]

-- | The schema of an object with these properties and these required names.
objectSchema :: [(Text, Value)] -> [Text] -> Value
objectSchema props req =
  object
    [ "type" .= ("object" :: Text),
      "properties" .= object [K.fromText k .= v | (k, v) <- props],
      "required" .= req,
      "additionalProperties" .= False
    ]

-- Reading arguments ----------------------------------------------------

-- | A missing or wrong argument.
argError :: Text -> Text -> Either CallError a
argError k why = Left (BadArguments ("The argument '" <> k <> "' " <> why))

optional' :: Args -> Text -> (Value -> Maybe a) -> Text -> Either CallError (Maybe a)
optional' args k f what = case KM.lookup (K.fromText k) args of
  Nothing -> Right Nothing
  Just Null -> Right Nothing
  Just v -> maybe (argError k ("must be " <> what <> ".")) (Right . Just) (f v)

required :: Args -> Text -> (Value -> Maybe a) -> Text -> Either CallError a
required args k f what = optional' args k f what >>= maybe (argError k "is missing.") Right

-- | Is a key present in the JSON object with a non-null value?
hasPresent :: K.Key -> Args -> Bool
hasPresent k args = case KM.lookup k args of
  Just Null -> False
  Just _ -> True
  Nothing -> False

asText :: Value -> Maybe Text
asText (String t) = Just t
asText _ = Nothing

asInt :: Value -> Maybe Int
asInt v@(Number _) = case A.fromJSON v of
  A.Success n -> Just n
  A.Error _ -> Nothing
asInt _ = Nothing

asDouble :: Value -> Maybe Double
asDouble v@(Number _) = case A.fromJSON v of
  A.Success x -> Just x
  A.Error _ -> Nothing
asDouble _ = Nothing

asBool :: Value -> Maybe Bool
asBool (Bool b) = Just b
asBool _ = Nothing

asObject :: Value -> Maybe Args
asObject (Object o) = Just o
asObject _ = Nothing

asList :: (Value -> Maybe a) -> Value -> Maybe [a]
asList f (Array xs) = traverse f (foldr (:) [] xs)
asList _ _ = Nothing

-- | Turn an 'AkyuuError' from a check into 'BadArguments', with its text.
check :: Either AkyuuError a -> Either CallError a
check = first (BadArguments . describe)

-- | Check a value for the @kind@ or @agent@ header ('checkField').
fieldArg :: Text -> Text -> Either CallError Text
fieldArg header = check . first fromBuild . checkField header

-- | The @agent@ of a write: required, or else the default author.
agentArg :: Maybe Text -> Args -> Either CallError Text
agentArg author args =
  maybe (required args "agent" asText "a string") (\a -> fromMaybe a <$> optional' args "agent" asText "a string") author
    >>= fieldArg "agent"

-- | A number that must be at least a lower bound.
atLeast :: Text -> Int -> Int -> Either CallError Int
atLeast k lo v
  | v >= lo = Right v
  | otherwise = argError k ("must be at least " <> T.pack (show lo) <> ".")

-- | One of a fixed set of names: the argument, the verb and the end of the
-- error, and the names with their values.
enumArg :: Text -> Text -> Text -> [(Text, a)] -> Text -> Either CallError a
enumArg k verb why names t = maybe (argError k (verb <> " '" <> t <> "'" <> why)) Right (lookup t names)

-- | One replacement of @amend@ or @revise@.
replacement :: Args -> Either CallError Amend.Edit
replacement o = Amend.Replace <$> required o "from" asText "a string" <*> required o "to" asText "a string"

parseId :: Text -> Either CallError Id
parseId t = check (first (BadId t) (Id.parse t))

parseName :: Text -> Either CallError Name
parseName t = check (first (BadName t) (mkName t))

-- | The fewest hex digits of an id prefix that a tool call may give.
minIdDigits :: Int
minIdDigits = 8

-- | Read an id that an agent gave: a whole id, or the start of one with
-- 'minIdDigits' hex digits or more. The @sha256-@ at the start is optional.
-- 'runTool' finds the memory of a prefix, after the disabled check.
idSpec :: Text -> Either CallError IdSpec
idSpec t
  | hex, n >= minIdDigits, n < 64 = Right (Prefix ("sha256-" <> digits))
  | hex, n == 64 = Full <$> parseId ("sha256-" <> digits)
  | hex,
    n > 0,
    n < minIdDigits =
      Left (BadArguments ("'" <> t <> "' is too short to name one memory. Give the whole id, or its first " <> T.pack (show minIdDigits) <> " or more hex digits."))
  | otherwise = Full <$> parseId t
  where
    digits = fromMaybe t (T.stripPrefix "sha256-" t)
    n = T.length digits
    hex = T.all (\c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) digits

idArg :: Args -> Text -> Either CallError IdSpec
idArg args k = required args k asText "a string" >>= idSpec

optIdArg :: Args -> Text -> Either CallError (Maybe IdSpec)
optIdArg args k = optional' args k asText "a string" >>= traverse idSpec

-- | An id that must be whole, for the replicated set.
fullIdArg :: Args -> Text -> Either CallError Id
fullIdArg args k = required args k asText "a string" >>= parseId

refArg :: Args -> Either CallError Name
refArg args = required args "ref" asText "a string" >>= parseName

-- New memories ---------------------------------------------------------

-- | A new memory whose edges point at ids of type @i@.
data Draft i = Draft
  { -- | The memory, with no edges.
    draftBase :: NewMemory,
    -- | Its edges.
    draftEdges :: [(EdgeType, i)]
  }
  deriving (Eq, Show, Functor, Foldable, Traversable)

-- | The memory of a draft whose ids are resolved.
finish :: Draft Id -> NewMemory
finish (Draft m es) = m {newEdges = newEdges m <> Set.fromList [Edge k i | (k, i) <- es]}

-- | The properties of a new memory.
memoryProps :: [(Text, Value)]
memoryProps =
  [ ("kind", stringSchema "The kind of memory, for example fact, preference or decision. One line, no space at either end."),
    ("agent", stringSchema "The name of the agent that writes the memory. One line, no space at either end."),
    ("body", stringSchema "The text of the memory. It can have many lines."),
    ("about", idsSchema "Exact memory versions that this memory is about. A live memory retains its ID targets."),
    ("about_refs", refsSchema "Topics that this memory is about. Each ref must exist. The link follows its current value; it does not retain an old version. Use about for one exact version."),
    ("derived_from", idsSchema "Exact memory versions used as evidence. A live memory retains these targets."),
    ("refines", idsSchema "Exact memory versions that this memory adds detail to. A live memory retains these targets.")
  ]

-- | The edges of a new memory, from the lists of ids, with the reader of one
-- id.
edgesArg :: (Text -> Either CallError i) -> Args -> [(Text, EdgeType)] -> Either CallError [(EdgeType, i)]
edgesArg idOf args kinds = concat <$> traverse one kinds
  where
    one (k, kind) = do
      ts <- fromMaybe [] <$> optional' args k (asList asText) "a list of id strings"
      map ((,) kind) <$> traverse idOf ts

-- | The refs of the about-ref links of a new memory.
aboutRefsArg :: Args -> Either CallError (Set.Set Name)
aboutRefsArg args = do
  ts <- fromMaybe [] <$> optional' args "about_refs" (asList asText) "a list of ref names"
  Set.fromList <$> traverse parseName ts

-- | A new memory: the reader of one id, the default author ('Nothing': the
-- call must give the agent), the arguments, and the kinds of edge.
memoryArg :: (Text -> Either CallError i) -> Maybe Text -> Args -> [(Text, EdgeType)] -> Either CallError (Draft i)
memoryArg idOf author args kinds = do
  k <- required args "kind" asText "a string" >>= fieldArg "kind"
  a <- agentArg author args
  b <- required args "body" asText "a string"
  es <- edgesArg idOf args kinds
  rs <- aboutRefsArg args
  pure (Draft NewMemory {newKind = k, newAgent = a, newEdges = Set.empty, newBody = b, newAboutRefs = rs} es)

plainEdges :: [(Text, EdgeType)]
plainEdges = [("about", About), ("derived_from", DerivedFrom), ("refines", Refines)]

supersedingEdges :: [(Text, EdgeType)]
supersedingEdges = plainEdges <> [("supersedes", Supersedes)]
