{ mkDerivation, aeson, base, base16-bytestring, bytestring
, containers, cryptohash-sha256, directory, file-embed, filelock
, filepath, http-types, lib, network, optparse-applicative, process
, sqlite-simple, stm, streaming-commons, tasty, tasty-hunit
, tasty-quickcheck, temporary, text, time, toml-parser
, transformers, unix, vector, wai, warp
}:
mkDerivation {
  pname = "akyuu";
  version = "0.5.1.0";
  src = ./.;
  isLibrary = true;
  isExecutable = true;
  libraryHaskellDepends = [
    aeson base base16-bytestring bytestring containers
    cryptohash-sha256 directory file-embed filelock filepath http-types
    network optparse-applicative process sqlite-simple stm
    streaming-commons text time toml-parser transformers unix vector wai warp
  ];
  executableHaskellDepends = [ base ];
  testHaskellDepends = [
    aeson base base16-bytestring bytestring containers
    cryptohash-sha256 directory filelock filepath http-types
    optparse-applicative process sqlite-simple tasty tasty-hunit
    tasty-quickcheck temporary text time unix vector wai
  ];
  benchmarkHaskellDepends = [
    aeson base bytestring containers directory filepath text time
  ];
  homepage = "https://github.com/lillycham/akyuu";
  description = "A content-addressed memory store for AI agents";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "akyuu";
}
