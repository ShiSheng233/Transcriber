"""Convert a Hugging Face Whisper checkpoint to mlx-whisper's format at any dtype.

mlx-whisper's convert.py only offers float16 and float32 on its command line,
but its convert() works with any MLX dtype. This calls it with the requested
dtype (bfloat16 keeps ChickenRice at its trained precision) and saves the
result exactly as convert.py's main block does.

Run inside an environment with the pinned mlx-whisper (see the Makefile):
    python convert_whisper_to_mlx.py CONVERT_PY MODEL_DIR OUTPUT_DIR DTYPE
"""

import importlib.util
import json
import sys
from dataclasses import asdict
from pathlib import Path
from tempfile import TemporaryDirectory

import mlx.core as mx
from mlx.utils import tree_flatten


def load_converter(path: Path):
    spec = importlib.util.spec_from_file_location("mlx_whisper_convert", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def require_tied_output_projection(checkpoint: Path) -> None:
    """The Swift decoder uses the token embedding for its output projection."""
    weights = mx.load(str(checkpoint))
    projection = weights.get("proj_out.weight")
    if projection is None:
        return  # HF omits the duplicate tensor when saving tied weights.
    embedding = weights["model.decoder.embed_tokens.weight"]
    # Compare the original values before a lower-precision conversion can
    # round separate weights to the same value. MLX's converter drops proj_out.
    if not mx.array_equal(projection.astype(mx.float32), embedding.astype(mx.float32)).item():
        sys.exit("error: proj_out.weight differs from model.decoder.embed_tokens.weight")


def main() -> None:
    converter_path, model_dir, output_dir, dtype_name = sys.argv[1:5]
    require_tied_output_projection(Path(model_dir) / "model.safetensors")
    converter = load_converter(Path(converter_path))
    model = converter.convert(model_dir, getattr(mx, dtype_name))

    output = Path(output_dir)
    output.mkdir(parents=True, exist_ok=True)
    config = asdict(model.dims)
    config["model_type"] = "whisper"
    # A cancelled write must not leave a partial checkpoint that make will reuse.
    with TemporaryDirectory(dir=output) as staging:
        weights = Path(staging) / "model.safetensors"
        dimensions = Path(staging) / "config.json"
        mx.save_safetensors(str(weights), dict(tree_flatten(model.parameters())))
        dimensions.write_text(json.dumps(config, indent=4))
        weights.replace(output / weights.name)
        dimensions.replace(output / dimensions.name)
    print(f"wrote {output} ({dtype_name})")


if __name__ == "__main__":
    main()
