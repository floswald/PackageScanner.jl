# Regenerate the parquet test fixtures: uv run --with pyarrow python write-parquet.py
# One small table written with each codec that turns up in replication
# packages. Brotli matters most: R's nanoparquet (rio's parquet reader) and the
# macOS CRAN build of arrow cannot decompress it.
import pyarrow as pa
import pyarrow.parquet as pq

table = pa.table({
    "id": list(range(1, 51)),
    "x": [i / 10 for i in range(50)],
    "name": [f"firm_{i}" for i in range(50)],
})
for codec in ["brotli", "snappy"]:
    pq.write_table(table, f"{codec}.parquet", compression=codec)
