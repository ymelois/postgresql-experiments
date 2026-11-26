{
  stdenv,
  meson,
  ninja,
  perl,
  bison,
  flex,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "postgresql";
  version = "19.0";

  src = fetchTarball {
    url = "https://ftp.postgresql.org/pub/source/v${finalAttrs.version}/postgresql-${finalAttrs.version}.tar.bz2";
    sha256 = "0ryw5al8cm9nrrcwxjsd2d3k8bb5bsv1yv952rkmw2s2mb1kvnly";
  };

  mesonAutoFeatures = "auto";

  nativeBuildInputs = [
    bison
    flex
    meson
    ninja
    perl
  ];
})
