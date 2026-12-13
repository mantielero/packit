## Custom error types for packit.
##
## Keep messages clear and actionable. Containers and codecs should raise
## these (or subclasses) rather than generic Defect/IOError where possible.

type
  PackitError* = object of CatchableError
    ## Base error for the packit library.

  PackitFormatError* = object of PackitError
    ## Raised when container data is malformed or unsupported.

  PackitCodecError* = object of PackitError
    ## Raised when compression/decompression fails.

  PackitChecksumError* = object of PackitError
    ## Raised when integrity verification fails (e.g. CRC32 mismatch).

  PackitIOError* = object of PackitError
    ## Raised on I/O failures specific to packit operations.

  PackitLimitError* = object of PackitError
    ## Raised when safety limits are exceeded (e.g. decompression bomb guards).

  PackitUnsupportedError* = object of PackitError
    ## Raised when a requested container/codec/feature is not supported.

  PackitAuthError* = object of PackitError
    ## Raised when decryption fails authentication (wrong password)
    ## or no password was supplied for an encrypted entry.

proc packitFormat*(msg: string): ref PackitFormatError =
  ## Convenience constructor for format errors.
  new(result)
  result.msg = msg

proc packitCodec*(msg: string): ref PackitCodecError =
  ## Convenience constructor for codec errors.
  new(result)
  result.msg = msg

proc packitChecksum*(msg: string): ref PackitChecksumError =
  ## Convenience constructor for checksum errors.
  new(result)
  result.msg = msg

proc packitIO*(msg: string): ref PackitIOError =
  ## Convenience constructor for I/O errors.
  new(result)
  result.msg = msg

proc packitLimit*(msg: string): ref PackitLimitError =
  ## Convenience constructor for limit errors.
  new(result)
  result.msg = msg

proc packitUnsupported*(msg: string): ref PackitUnsupportedError =
  ## Convenience constructor for unsupported-feature errors.
  new(result)
  result.msg = msg

proc packitAuth*(msg: string): ref PackitAuthError =
  ## Convenience constructor for authentication errors.
  new(result)
  result.msg = msg
