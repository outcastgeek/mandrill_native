from binary_header import main as binary_header
from bytes import main as bytes
from frame import main as frame
from ndjson import main as ndjson
from ndjson_encode import main as ndjson_encode


def main() raises:
    binary_header()
    bytes()
    frame()
    ndjson()
    ndjson_encode()
