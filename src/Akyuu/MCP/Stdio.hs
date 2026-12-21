-- | The stdio transport: one JSON message on each line of stdin, and one on
-- each line of stdout. Stdout carries only protocol messages. Logs go to
-- stderr. "Akyuu.MCP.Http" is the other transport.
module Akyuu.MCP.Stdio
  ( serve,
    serveReplica,
    firstLine,
    readLinesFrom,
  )
where

import Akyuu.MCP.Config (McpConfig)
import Akyuu.MCP.Protocol (McpTool, answerValue, decodeLine, logLine, maxRequestLine, parseErrorAnswer, sessionConfig)
import Akyuu.MCP.Replica (runReplicaTool)
import Akyuu.MCP.Run (runTool)
import Akyuu.MCP.Tool (ToolResult)
import Akyuu.Ops (Env)
import Akyuu.Sync.Topics qualified as Topics
import Control.Monad (unless, when)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as B
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text qualified as T
import System.IO (BufferMode (BlockBuffering), hFlush, hSetBinaryMode, hSetBuffering, stdin, stdout)

-- | Serve the protocol on stdin and stdout until stdin ends.
--
-- Each answer is one line of JSON on stdout, and stdout is flushed after
-- each one. A tool that throws an exception (a bug) gives an error result,
-- and the server goes on. Logs go to stderr.
serve :: McpConfig -> Env -> IO ()
serve cfg env = serveUsing cfg (\now -> runTool now env)

serveReplica :: McpConfig -> Topics.LocalReplica -> IO ()
serveReplica cfg local = serveUsing cfg (\now -> runReplicaTool now local)

serveUsing :: (McpTool c) => McpConfig -> (McpConfig -> c -> IO ToolResult) -> IO ()
serveUsing cfg run = do
  hSetBinaryMode stdin True
  hSetBinaryMode stdout True
  hSetBuffering stdout (BlockBuffering Nothing)
  logLine "akyuu mcp: ready on stdio"
  cfgRef <- newIORef cfg
  readLinesFrom maxRequestLine (BS.hGetSome stdin 65536) (mapM_ (either reply (serveMessage cfgRef)) . decodeLine) (reply tooLongError)
  logLine "akyuu mcp: stdin closed, stopping"
  where
    tooLongError =
      parseErrorAnswer ("a request is over " <> T.pack (show maxRequestLine) <> " bytes")

    -- One message: take the agent from an initialize request, and answer.
    serveMessage cfgRef val = do
      now0 <- readIORef cfgRef
      let now = sessionConfig now0 val
      when (now /= now0) (modifyIORef' cfgRef (const now))
      answerValue now (run now) val >>= mapM_ reply

    -- One protocol message on stdout, as one line, streamed via Builder.
    reply v = B.hPutBuilder stdout (A.fromEncoding (A.toEncoding v) <> B.char7 '\n') >> hFlush stdout

-- | The end of the first request line in a buffer: the line without its
-- newline, and the bytes behind the newline. 'Nothing' when the buffer does
-- not hold a newline yet. serve uses it to read the requests off stdin; the
-- tests call it on its own.
firstLine :: BS.ByteString -> Maybe (BS.ByteString, BS.ByteString)
firstLine buf = case BS.elemIndex 10 buf of
  Just i -> Just (BS.take i buf, BS.drop (i + 1) buf)
  Nothing -> Nothing

-- | Read lines in O(n) time from an arbitrary chunk source (returning
-- 'BS.empty' on EOF), enforcing a per-line byte limit. Oversized lines are
-- skipped through their terminating newline before calling @onTooLong@,
-- keeping the stream aligned for subsequent lines.
readLinesFrom :: Int -> IO BS.ByteString -> (BS.ByteString -> IO ()) -> IO () -> IO ()
readLinesFrom limit readChunk onLine onTooLong = loop [] 0 BS.empty
  where
    dropUntilNewline = do
      chunk <- readChunk
      if BS.null chunk
        then pure BS.empty
        else case firstLine chunk of
          Just (_, rest) -> pure rest
          Nothing -> dropUntilNewline

    loop revChunks accLen buf = case firstLine buf of
      Just (prefix, rest) -> do
        let lineLen = accLen + BS.length prefix
        if lineLen > limit
          then onTooLong
          else do
            let line = if null revChunks then prefix else BS.concat (reverse (prefix : revChunks))
            onLine line
        loop [] 0 rest
      Nothing -> do
        let nextLen = accLen + BS.length buf
        if nextLen > limit
          then do
            rest <- dropUntilNewline
            onTooLong
            loop [] 0 rest
          else do
            let chunks' = if BS.null buf then revChunks else buf : revChunks
            chunk <- readChunk
            if BS.null chunk
              then unless (nextLen == 0) (onLine (BS.concat (reverse chunks')))
              else loop chunks' nextLen chunk
