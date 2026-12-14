#!/bin/sh
set -eu

# Start a one-request loopback server on an OS-assigned port and pass its URL to curl.
status=0
http_code=$(perl -MIO::Socket::INET -e '
  my $server = IO::Socket::INET->new(
    LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 1, Proto => "tcp"
  ) or die "listen: $!";
  my $url = "http://127.0.0.1:" . $server->sockport . "/healthz";
  defined(my $pid = fork()) or die "fork: $!";
  if ($pid == 0) {
    alarm 10;
    my $client = $server->accept or die "accept: $!";
    while (my $line = <$client>) { last if $line eq "\r\n"; }
    print $client "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    close $client or die "close response: $!";
    exit 0;
  }
  close $server;
  my $result = system(@ARGV, $url);
  kill "TERM", $pid if $result != (22 << 8);
  waitpid($pid, 0);
  die "HTTP fixture failed" if $result == (22 << 8) && $? != 0;
  exit($result == -1 || ($result & 127) ? 1 : $result >> 8);
' -- curl --disable --noproxy '*' --max-time 5 --fail --silent --output /dev/null --write-out '%{http_code}') || status=$?

if [ "$status" -ne 22 ] || [ "$http_code" != 503 ]; then
  printf 'expected curl --fail to exit 22 on HTTP 503, got exit %s and HTTP %s\n' "$status" "$http_code" >&2
  exit 1
fi
