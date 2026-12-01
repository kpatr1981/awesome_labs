"""safe_load.load(path) -> the model's state dict (OrderedDict of name -> (shape, array)).

Only the classes a state dict needs can be loaded; anything else raises UnpicklingError
before it is ever called.
"""
import io
import pickle
import zipfile

ALLOWED = {("collections", "OrderedDict"), ("array", "array"), ("array", "_array_reconstructor")}


class SafeUnpickler(pickle.Unpickler):
    def find_class(self, module, name):
        if (module, name) in ALLOWED:
            return super().find_class(module, name)
        raise pickle.UnpicklingError(f"refusing to load {module}.{name}")


def load(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:2] == b"PK":                                   # torch-style zip
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            names = [n for n in z.namelist() if n.endswith("/data.pkl") or n == "data.pkl"]
            if len(names) != 1:
                raise pickle.UnpicklingError(f"expected one data.pkl, found {names}")
            data = z.read(names[0])
    return SafeUnpickler(io.BytesIO(data)).load()
