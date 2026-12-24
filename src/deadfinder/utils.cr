module Deadfinder
  IGNORED_SCHEMES = ["mailto:", "tel:", "sms:", "data:", "file:", "javascript:", "#"]

  # Byte-order mark that Windows/Excel-exported URL lists carry on their first
  # line. It is not whitespace, so `String#strip` leaves it attached to the URL
  # and quietly corrupts the very first target.
  UTF8_BOM = "\uFEFF"

  def self.ignore_scheme?(url : String) : Bool
    IGNORED_SCHEMES.any? { |scheme| url.starts_with?(scheme) }
  end

  # Returns nil when `url` can be used as a scan target, or a human-readable
  # reason why it cannot. Everything rejected here only produces a confusing
  # failure downstream — a bare domain and a stray shell token both raise
  # "URI is missing a host", `file:///etc/hosts` parses to an empty host and
  # tries to connect to `:80`, and `ftp://host/x` would be fetched as plain
  # HTTP — so callers report the reason and skip the target instead.
  def self.http_target_error(url : String) : String?
    validate_target(url, explain: true)
  end

  # Bulk readers only need a verdict. Do not quote potentially huge lines
  # or allocate error messages that would be discarded immediately.
  def self.http_target?(url : String) : Bool
    validate_target(url, explain: false).nil?
  end

  private def self.validate_target(url : String, *, explain : Bool) : String?
    trimmed = url.strip
    return "empty URL" if trimmed.empty?

    # Only the diagnostic path needs to distinguish a missing scheme
    # from an unsupported one. Both supported schemes start with h.
    return "invalid URL" unless explain || trimmed.starts_with?('h') || trimmed.starts_with?('H')

    uri = begin
      URI.parse(trimmed)
    rescue ex
      return "invalid URL" unless explain
      return "invalid URL #{url.inspect}: #{ex.message}"
    end

    scheme = uri.scheme
    if scheme.nil?
      return "invalid URL" unless explain
      return "invalid URL #{url.inspect}: missing scheme, did you mean https://#{trimmed}?"
    end
    unless scheme == "http" || scheme == "https"
      return "invalid URL" unless explain
      return "invalid URL #{url.inspect}: unsupported scheme #{scheme.inspect} (only http and https are supported)"
    end
    if uri.host.presence.nil?
      return "invalid URL" unless explain
      return "invalid URL #{url.inspect}: missing host"
    end

    nil
  end

  def self.clean_link(text : String) : String
    # Browsers strip ASCII tab/newline/CR from inside a URL before navigating,
    # so `java\tscript:alert(1)` is a javascript: link to them. Mirror that here
    # so such obfuscated pseudo-schemes are caught by ignore_scheme? below
    # instead of being resolved into a bogus request target.
    if text.includes?('\t') || text.includes?('\n') || text.includes?('\r')
      text = text.delete("\t\n\r")
    end
    text.strip
  end

  def self.generate_url(text : String, base_url : String | URI) : String?
    resolve_link(clean_link(text), base_url)
  end

  # Resolves a normalized link. Callers handling fragment-only references
  # themselves can share the result of clean_link with this method.
  def self.resolve_link(node : String, base_url : String | URI) : String?
    return nil if node.empty?
    return node if node.starts_with?("http://") || node.starts_with?("https://")
    return nil if ignore_scheme?(node)

    # URL schemes are case-insensitive (RFC 3986 §3.1), so `HTTP://` / `HTTPS://`
    # are absolute URLs too. Normalize only the scheme to lowercase — the rest of
    # the URL is left verbatim — so downstream SSL detection (`scheme == "https"`)
    # works and the link isn't silently dropped by the resolver below.
    if node.starts_with?('h') || node.starts_with?('H')
      if node.size >= 7 && node[0, 7].compare("http://", case_insensitive: true) == 0
        return "http://" + node[7..]
      elsif node.size >= 8 && node[0, 8].compare("https://", case_insensitive: true) == 0
        return "https://" + node[8..]
      end
    end

    begin
      base_uri = base_url.is_a?(URI) ? base_url : URI.parse(base_url)
      return nil unless base_uri.scheme && base_uri.host

      resolved = base_uri.resolve(node)
      if resolved.scheme == "http" || resolved.scheme == "https"
        resolved.to_s
      else
        nil
      end
    rescue
      nil
    end
  end
end
