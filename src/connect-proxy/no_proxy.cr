require "../connect-proxy"

# Matching for the `no_proxy` list, the hosts that should be connected to
# directly, bypassing the proxy.
#
# A comma (or whitespace) separated list, in the same format as the
# conventional `no_proxy` / `NO_PROXY` environment variables:
#
# * `*` bypasses the proxy for every host
# * `example.com`, `.example.com` and `*.example.com` all match
#   `example.com` and any of its subdomains
# * `192.168.0.1` or `::1` match that IP address
# * `10.0.0.0/8` or `fd00::/8` match any IP address in that range
# * any entry may be suffixed with `:port` to only match that port,
#   IPv6 addresses must then be bracketed, i.e. `[::1]:8080`
#
# Hostnames are not resolved, so an IP or range entry only matches
# requests made to an IP address. Malformed entries are ignored.
class ConnectProxy
  # Checks if a proxy is configured and should be used to connect to this host
  def self.behind_proxy?(host : String?, port : Int32? = nil) : Bool
    behind_proxy? && !no_proxy?(host, port)
  end

  # Checks if the `no_proxy` list excludes this host from the proxy
  def self.no_proxy?(host : String?, port : Int32? = nil) : Bool
    return false unless host
    return false unless list = no_proxy

    host = host.strip.downcase.lchop('[').rchop(']').rchop('.')
    return false if host.empty?

    host_ip = ip_bytes(host)
    list.downcase.split(/[\s,]+/, remove_empty: true).any? do |entry|
      no_proxy_match?(entry, host, host_ip, port)
    end
  end

  private def self.no_proxy_match?(entry : String, host : String, host_ip : Bytes?, port : Int32?) : Bool
    return true if entry == "*"

    return false unless parsed = split_host_port(entry)
    entry, entry_port = parsed
    return false if entry.empty?
    if entry_port
      return false unless entry_port == port
    end

    # IP address range
    if entry.includes?('/')
      return false unless host_ip
      network, _, bits = entry.partition('/')
      return false unless bits.size.in?(1..3) && bits.each_char.all?(&.ascii_number?)
      return false unless network_ip = ip_bytes(network)
      return ip_in_range?(host_ip, network_ip, bits.to_i)
    end

    # IP address
    if entry_ip = ip_bytes(entry)
      return entry_ip == host_ip
    end

    # domain name, matches the domain itself and any subdomains
    return false if host_ip
    domain = entry.lchop('*').lchop('.').rchop('.')
    return false if domain.empty?
    return true if host == domain

    # host ends with ".domain"
    host.bytesize > domain.bytesize &&
      host.ends_with?(domain) &&
      host.byte_at(host.bytesize - domain.bytesize - 1) == '.'.ord
  end

  # splits `host:port`, `[ipv6]:port` and bare IPv6 addresses,
  # returns nil if the entry is malformed
  private def self.split_host_port(entry : String) : Tuple(String, Int32?)?
    if entry.starts_with?('[')
      address, closed, rest = entry.lchop('[').partition(']')
      return nil if closed.empty?
      return {address, nil} if rest.empty?
      return nil unless rest.starts_with?(':') && (port = parse_port(rest.lchop(':')))
      {address, port}
    elsif entry.count(':') == 1
      address, _, port = entry.partition(':')
      return nil unless valid_port = parse_port(port)
      {address, valid_port}
    else
      {entry, nil}
    end
  end

  private def self.parse_port(port : String) : Int32?
    return nil unless port.size.in?(1..5) && port.each_char.all?(&.ascii_number?)
    value = port.to_i
    value if value.in?(1..65535)
  end

  private def self.ip_in_range?(ip : Bytes, network : Bytes, prefix : Int32) : Bool
    return false unless ip.size == network.size
    return false if prefix > ip.size * 8

    full_bytes, remaining_bits = prefix.divmod(8)
    return false unless ip[0, full_bytes] == network[0, full_bytes]
    return true if remaining_bits == 0

    mask = (0xFF_u8 << (8 - remaining_bits))
    (ip[full_bytes] & mask) == (network[full_bytes] & mask)
  end

  # the address bytes of an IPv4 or IPv6 address, nil for anything else
  private def self.ip_bytes(address : String) : Bytes?
    address.includes?(':') ? ipv6_bytes(address) : ipv4_bytes(address)
  end

  # only accepts the four part dotted decimal form. Parts with leading zeros
  # are rejected as the system resolver treats them as octal, so `010.0.0.1`
  # connects to 8.0.0.1, not 10.0.0.1
  private def self.ipv4_bytes(address : String) : Bytes?
    return nil unless address[0]?.try(&.ascii_number?)
    parts = address.split('.')
    return nil unless parts.size == 4

    bytes = Bytes.new(4)
    parts.each_with_index do |part, index|
      return nil unless part.size.in?(1..3) && part.each_char.all?(&.ascii_number?)
      return nil if part.size > 1 && part[0] == '0'
      return nil unless value = part.to_u8?
      bytes[index] = value
    end
    bytes
  end

  private def self.ipv6_bytes(address : String) : Bytes?
    # ignore any zone index, i.e. fe80::1%eth0
    address = address.split('%', 2).first
    compressed = address.includes?("::")
    head, _, tail = address.partition("::")
    return nil if tail.includes?("::")

    groups = [] of UInt16
    head_size = 0
    {head, tail}.each_with_index do |part, part_index|
      next if part.empty?
      fields = part.split(':')
      fields.each_with_index do |field, index|
        # an embedded IPv4 address may only appear at the very end
        if field.includes?('.')
          return nil unless (part_index == 1 || !compressed) && index == fields.size - 1
          return nil unless ipv4 = ipv4_bytes(field)
          groups << ((ipv4[0].to_u16 << 8) | ipv4[1])
          groups << ((ipv4[2].to_u16 << 8) | ipv4[3])
        else
          return nil unless field.size.in?(1..4) && field.each_char.all?(&.hex?)
          groups << field.to_u16(16)
        end
      end
      head_size = groups.size if part_index == 0
    end

    if compressed
      return nil if groups.size > 7
      groups = groups[0, head_size] + Array(UInt16).new(8 - groups.size, 0_u16) + groups[head_size..]
    else
      return nil unless groups.size == 8
    end

    bytes = Bytes.new(16)
    groups.each_with_index do |group, index|
      bytes[index * 2] = (group >> 8).to_u8
      bytes[index * 2 + 1] = (group & 0xFF).to_u8
    end
    bytes
  end
end
