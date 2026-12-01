"""safe_load.load(path) -> the model's state dict (OrderedDict of name -> (shape, array))."""
import pickle


def load(path):
    with open(path, "rb") as f:
        return pickle.load(f)
