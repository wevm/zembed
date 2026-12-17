"""The tokenizer behind `tokenize`.

`TokenizerIter` lands with the tokenizer port. Until then it raises, and `tokenize` imports.
"""


class TokenizerIter:
    def __init__(self, readline, *, extra_tokens=False, encoding=None):
        self._readline = readline
        self._extra_tokens = extra_tokens
        self._encoding = encoding

    def __iter__(self):
        return self

    def __next__(self):
        raise NotImplementedError("_tokenize.TokenizerIter")
