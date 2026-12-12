-- | The query text for an SQLite FTS5 index. The text index of the cache
-- ("Akyuu.Cache") and the search of a replica ("Akyuu.Sync.Search") both use
-- it. This module is pure.
module Akyuu.Fts
  ( ftsQuery,
  )
where

import Data.Text (Text)
import Data.Text qualified as T

-- | Make an FTS5 query from the text of a search.
--
-- Split the text at white space. Put each word in double quotes, and double
-- each @"@ inside the word. Join the words with a space, which means AND in
-- FTS5. A text without words gives the empty text.
--
-- A NUL character (@\\0@) counts as white space. SQLite reads the query as a C
-- string, so a NUL would end it in the middle of a quoted word, and the
-- query would be an error.
--
-- FTS5 gives an error for a bare @foo-bar@, @AND@ or an open quote. A word in
-- quotes is always a plain phrase, so the query is always valid.
ftsQuery :: Text -> Text
ftsQuery = T.unwords . map quote . T.words . T.map nulToSpace
  where
    quote w = "\"" <> T.replace "\"" "\"\"" w <> "\""
    nulToSpace '\0' = ' '
    nulToSpace c = c
