#!/usr/bin/env bash
#
# build.sh — simple Bash build system for C / C++ / Objective-C.
#
# Commands:
#   ./build.sh                 Build all targets
#   ./build.sh <target>        Build one target
#   ./build.sh list            List targets
#   ./build.sh rebuild         Force rebuild all targets
#   ./build.sh rebuild <name>  Force rebuild one target
#   ./build.sh clean           Remove build output
#
#   ./build.sh init            Create missing cfg files for all main files
#   ./build.sh init --force    Overwrite existing cfg files
#
# Target discovery:
#   A target is normally a file named:
#     main.c main.cpp main.cc main.cxx main.m main.mm
#
# Configuration:
#   Put a cfg file next to the main file:
#     main.c.cfg
#     main.cpp.cfg
#     main.m.cfg
#
#   Optional shared directory config:
#     build.cfg
#
# Config variables:
#   BIN         Output binary name
#   SOURCES     Source files for the binary
#
#   CC          C compiler
#   CXX         C++ compiler
#   OBJC        Objective-C compiler
#   OBJCXX      Objective-C++ compiler
#
#   CFLAGS      C compile flags
#   CXXFLAGS    C++ compile flags
#   OBJCFLAGS   Objective-C compile flags
#   OBJCXXFLAGS Objective-C++ compile flags
#
#   INCLUDES    Include directories, e.g. -Iinclude
#   LDFLAGS     Linker flags
#   LIBS        Libraries/frameworks, e.g. -lm or -framework Foundation

set -eo pipefail

ROOT_DIR="$(pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/build}"
OBJ_DIR="${OBJ_DIR:-$BUILD_DIR/obj}"
BIN_DIR="${BIN_DIR:-$BUILD_DIR/bin}"

# Uses GCC/Clang dependency files for header changes.
# Set USE_DEPS=0 if your compiler does not support -MMD -MP.
USE_DEPS="${USE_DEPS:-1}"

MODE="build"
FORCE=0
REQUESTED=""
matched=0
targets_found=0

usage() {
  cat <<'EOF'
Usage:
  ./build.sh                 Build all targets
  ./build.sh <target>        Build one target
  ./build.sh list            List targets
  ./build.sh rebuild         Force rebuild all targets
  ./build.sh rebuild <name>  Force rebuild one target
  ./build.sh clean           Remove build output

  ./build.sh init            Create missing cfg files for all main files
  ./build.sh init --force    Overwrite existing cfg files

Target discovery:
  A target is usually a file named:
    main.c main.cpp main.cc main.cxx main.m main.mm

Configuration:
  Put a cfg file next to the main file:
    main.c.cfg
    main.cpp.cfg
    main.m.cfg

  Optional shared directory config:
    build.cfg

Example main.c.cfg:
  BIN="hello"
  CC="clang"
  CFLAGS="-std=c11 -O2 -Wall"
  LIBS="-lm"
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

for arg in "$@"; do
  case "$arg" in
    clean)
      MODE="clean"
      ;;
    list)
      MODE="list"
      ;;
    rebuild)
      MODE="build"
      FORCE=1
      ;;
    init)
      MODE="init"
      ;;
    --force)
      FORCE=1
      ;;
    help|-h|--help)
      MODE="help"
      ;;
    *)
      REQUESTED="$arg"
      ;;
  esac
done

# Allow:
#   ./build.sh init force
# as a convenience.
if [[ "$MODE" == "init" ]]; then
  for arg in "$@"; do
    if [[ "$arg" == "force" ]]; then
      FORCE=1
    fi
  done
fi

case "$MODE" in
  clean)
    rm -rf "$BUILD_DIR"
    echo "Cleaned $BUILD_DIR"
    exit 0
    ;;
  help)
    usage
    exit 0
    ;;
  list)
    printf "%-25s %s\n" "TARGET" "MAIN FILE"
    ;;
esac

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

run() {
  echo "+ $*"
  "$@"
}

deps_changed() {
  local obj="$1"
  local dep="${obj%.o}.d"

  if [[ "$USE_DEPS" != "1" ]]; then
    return 1
  fi

  if [[ ! -f "$dep" ]]; then
    return 1
  fi

  local files
  # GCC/Clang .d files look like:
  #   obj.o: src.c header.h
  # Remove line continuations and the "obj.o:" part.
  files="$(sed -e 's/\\$//' -e 's/^[^:]*://' "$dep" | tr '\n' ' ')"

  local f
  for f in $files; do
    if [[ -f "$f" && "$f" -nt "$obj" ]]; then
      return 0
    fi
  done

  return 1
}

find_targets() {
  find "$ROOT_DIR" -path "$BUILD_DIR" -prune -o -type f \
    \( \
      -name main.c \
      -o -name main.cpp \
      -o -name main.cc \
      -o -name main.cxx \
      -o -name main.m \
      -o -name main.mm \
    \) -print | sort
}

# ---------------------------------------------------------------------------
# init: generate missing cfg files
# ---------------------------------------------------------------------------

init_one() {
  local src="$1"

  # By default this creates:
  #   main.c.cfg
  #   main.cpp.cfg
  #   main.m.cfg
  #
  # If you prefer build.cfg instead, change the next line to:
  #   local cfg="$(dirname "$src")/build.cfg"
  local cfg="$src.cfg"

  if [[ -f "$cfg" ]]; then
    if [[ $FORCE -eq 1 ]]; then
      echo "[init] overwriting $cfg"
    else
      echo "[skip] $cfg already exists"
      return 0
    fi
  fi

  local src_dir bin
  src_dir="$(dirname "$src")"
  bin="$(basename "$src_dir")"

  if [[ "$bin" == "." || "$bin" == "/" ]]; then
    bin="$(basename "${src%.*}")"
  fi

  case "$src" in
    *.c)
      cat > "$cfg" <<EOF
# Generated by: ./build.sh init
# Edit this file to configure this target.

BIN="$bin"

CC="cc"
CFLAGS="-O2 -Wall"

# INCLUDES="-I\$ROOT_DIR/include"

# SOURCES="$(basename "$src")"

# LIBS="-lm"
EOF
      ;;

    *.cpp|*.cc|*.cxx)
      cat > "$cfg" <<EOF
# Generated by: ./build.sh init
# Edit this file to configure this target.

BIN="$bin"

CXX="c++"
CXXFLAGS="-std=c++17 -O2 -Wall"

# INCLUDES="-I\$ROOT_DIR/include"

# SOURCES="$(basename "$src")"

# LIBS=""
EOF
      ;;

    *.m)
      cat > "$cfg" <<EOF
# Generated by: ./build.sh init
# Edit this file to configure this target.

BIN="$bin"

OBJC="clang"
OBJCFLAGS="-fobjc-arc -O2 -Wall"

# INCLUDES="-I\$ROOT_DIR/include"

# SOURCES="$(basename "$src")"

# LIBS="-framework Foundation"
EOF
      ;;

    *.mm)
      cat > "$cfg" <<EOF
# Generated by: ./build.sh init
# Edit this file to configure this target.

BIN="$bin"

OBJCXX="clang++"
OBJCXXFLAGS="-std=c++17 -fobjc-arc -O2 -Wall"

# INCLUDES="-I\$ROOT_DIR/include"

# SOURCES="$(basename "$src")"

# LIBS="-framework Foundation"
EOF
      ;;
  esac

  echo "[init] wrote $cfg"
}

if [[ "$MODE" == "init" ]]; then
  init_found=0

  while IFS= read -r target; do
    init_found=1
    init_one "$target"
  done < <(find_targets)

  if [[ $init_found -eq 0 ]]; then
    echo "No main files found to initialize." >&2
    exit 1
  fi

  exit 0
fi

# ---------------------------------------------------------------------------
# Build one target
# ---------------------------------------------------------------------------

build_one() {
  local src="$1"
  local src_dir cfg
  src_dir="$(dirname "$src")"
  cfg="$src.cfg"

  # Per-target defaults.
  # Config files can override these.
  local BIN="" SOURCES=""

  # Preserve environment values if present, but cfg files can override.
  local CC="${CC:-}" CXX="${CXX:-}" OBJC="${OBJC:-}" OBJCXX="${OBJCXX:-}"
  local CFLAGS="${CFLAGS:-}" CXXFLAGS="${CXXFLAGS:-}"
  local OBJCFLAGS="${OBJCFLAGS:-}" OBJCXXFLAGS="${OBJCXXFLAGS:-}"
  local INCLUDES="${INCLUDES:-}" LDFLAGS="${LDFLAGS:-}" LIBS="${LIBS:-}"

  # Optional shared directory settings.
  if [[ -f "$src_dir/build.cfg" ]]; then
    source "$src_dir/build.cfg"
  fi

  # Source-specific settings override directory settings.
  if [[ -f "$cfg" ]]; then
    source "$cfg"
  fi

  # Fill in defaults after config files are read.
  : "${CC:=cc}"
  : "${CXX:=c++}"
  : "${OBJC:=$CC}"
  : "${OBJCXX:=$CXX}"
  : "${OBJCFLAGS:=$CFLAGS}"
  : "${OBJCXXFLAGS:=$CXXFLAGS}"

  # Default binary name is the directory name.
  if [[ -z "$BIN" ]]; then
    BIN="$(basename "$src_dir")"

    # If main file is in the repository root, use the file name instead.
    if [[ "$BIN" == "." || "$BIN" == "/" ]]; then
      BIN="$(basename "${src%.*}")"
    fi
  fi

  # If user requested one target, skip non-matching ones.
  if [[ -n "$REQUESTED" ]]; then
    if [[ "$BIN" != "$REQUESTED" && "$src" != "$REQUESTED" && "$src_dir" != "$REQUESTED" ]]; then
      return 0
    fi
  fi

  matched=1

  # By default, build only the discovered main file.
  if [[ -z "$SOURCES" ]]; then
    SOURCES="$src"
  fi

  if [[ "$MODE" == "list" ]]; then
    printf "%-25s %s\n" "$BIN" "$src"
    return 0
  fi

  local -a sources=()
  local -a objects=()

  local s f rel obj

  # Resolve source files.
  #
  # Relative paths in SOURCES are checked first relative to the cfg/main file
  # directory, then relative to the repository root.
  for s in $SOURCES; do
    if [[ "$s" == /* ]]; then
      f="$s"
    elif [[ -f "$src_dir/$s" ]]; then
      f="$src_dir/$s"
    elif [[ -f "$ROOT_DIR/$s" ]]; then
      f="$ROOT_DIR/$s"
    else
      f=""
    fi

    if [[ -z "$f" || ! -f "$f" ]]; then
      echo "error: target '$BIN': cannot find source '$s'" >&2
      return 1
    fi

    sources+=("$f")

    rel="${f#"$ROOT_DIR"/}"
    obj="$OBJ_DIR/${rel%.*}.o"
    objects+=("$obj")
  done

  local out
  if [[ "$BIN" == /* ]]; then
    out="$BIN"
  else
    out="$BIN_DIR/$BIN"
  fi

  local need=0

  if [[ $FORCE -eq 1 || ! -f "$out" ]]; then
    need=1
  fi

  local i

  # Check whether any source/object needs compiling.
  if [[ $need -eq 0 ]]; then
    for i in "${!sources[@]}"; do
      if [[ ! -f "${objects[$i]}" ]]; then
        need=1
        break
      fi

      if [[ "${sources[$i]}" -nt "${objects[$i]}" ]]; then
        need=1
        break
      fi

      if deps_changed "${objects[$i]}"; then
        need=1
        break
      fi
    done
  fi

  # Check whether final binary needs relinking.
  if [[ $need -eq 0 ]]; then
    for obj in "${objects[@]}"; do
      if [[ "$obj" -nt "$out" ]]; then
        need=1
        break
      fi
    done
  fi

  if [[ $need -eq 0 ]]; then
    echo "[ ok ] $BIN"
    return 0
  fi

  echo "==> Building $BIN"
  mkdir -p "$(dirname "$out")"

  local has_cxx=0 has_objc=0 has_objcxx=0

  for f in "${sources[@]}"; do
    case "$f" in
      *.cpp|*.cc|*.cxx)
        has_cxx=1
        ;;
      *.m)
        has_objc=1
        ;;
      *.mm)
        has_objcxx=1
        ;;
    esac
  done

  local depflags=""
  if [[ "$USE_DEPS" == "1" ]]; then
    depflags="-MMD -MP"
  fi

  # Compile sources to objects.
  for i in "${!sources[@]}"; do
    local infile="${sources[$i]}"
    local outfile="${objects[$i]}"
    local compiler flags dep

    dep="${outfile%.o}.d"

    case "$infile" in
      *.c)
        compiler="$CC"
        flags="$INCLUDES $CFLAGS"
        ;;
      *.cpp|*.cc|*.cxx)
        compiler="$CXX"
        flags="$INCLUDES $CXXFLAGS"
        ;;
      *.m)
        compiler="$OBJC"
        flags="$INCLUDES $OBJCFLAGS"
        ;;
      *.mm)
        compiler="$OBJCXX"
        flags="$INCLUDES $OBJCXXFLAGS"
        ;;
      *)
        echo "error: unsupported file type: $infile" >&2
        return 1
        ;;
    esac

    if [[ $FORCE -eq 1 || ! -f "$outfile" || "$infile" -nt "$outfile" ]] || deps_changed "$outfile"; then
      mkdir -p "$(dirname "$outfile")"

      if [[ -n "$depflags" ]]; then
        run $compiler $flags $depflags -MF "$dep" -c "$infile" -o "$outfile"
      else
        run $compiler $flags -c "$infile" -o "$outfile"
      fi
    fi
  done

  # Choose linker based on source types.
  local linker="$CC"

  if [[ $has_objcxx -eq 1 ]]; then
    linker="$OBJCXX"
  elif [[ $has_cxx -eq 1 ]]; then
    linker="$CXX"
  elif [[ $has_objc -eq 1 ]]; then
    linker="$OBJC"
  fi

  run $linker $LDFLAGS "${objects[@]}" -o "$out" $LIBS
  echo "[done] $out"
}

# ---------------------------------------------------------------------------
# Main build loop
# ---------------------------------------------------------------------------

while IFS= read -r target; do
  targets_found=1
  build_one "$target"
done < <(find_targets)

if [[ $targets_found -eq 0 ]]; then
  echo "No targets found." >&2
  echo "Add a main.c, main.cpp, main.cc, main.cxx, main.m, or main.mm file." >&2
  exit 1
fi

if [[ -n "$REQUESTED" && $matched -eq 0 ]]; then
  echo "No target named '$REQUESTED' found." >&2
  echo "Try: $0 list" >&2
  exit 1
fi