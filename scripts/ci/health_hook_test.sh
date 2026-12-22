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
  my $code = $ENV{TEST_HTTP_CODE} // "503 Service Unavailable";
  my $loc = ($code =~ /^30/) ? "Location: http://127.0.0.1:$server->sockport/ok\r\n" : "";
  if ($pid == 0) {
    alarm 10;
    my $client = $server->accept or die "accept: $!";
    while (my $line = <$client>) { last if $line eq "\r\n"; }
    print $client "HTTP/1.1 $code\r\n${loc}Content-Length: 0\r\nConnection: close\r\n\r\n";
    close $client or die "close response: $!";
    exit 0;
  }
  close $server;
  my $result = system(@ARGV, $url);
  kill "TERM", $pid if $result != (22 << 8) && $result != (47 << 8);
  waitpid($pid, 0);
  die "HTTP fixture failed" if $result == (22 << 8) && $? != 0;
  exit($result == -1 || ($result & 127) ? 1 : $result >> 8);
' -- curl --disable --noproxy '*' --max-time 5 --fail --location --max-redirs 0 --silent --output /dev/null --write-out '%{http_code}') || status=$?

if [ "$status" -ne 22 ] || [ "$http_code" != 503 ]; then
  printf 'expected curl --fail to exit 22 on HTTP 503, got exit %s and HTTP %s\n' "$status" "$http_code" >&2
  exit 1
fi

for redir in "301 Moved Permanently" "302 Found"; do
  r_status=0
  r_code=$(TEST_HTTP_CODE="$redir" perl -MIO::Socket::INET -e '
    my $server = IO::Socket::INET->new(
      LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 1, Proto => "tcp"
    ) or die "listen: $!";
    my $url = "http://127.0.0.1:" . $server->sockport . "/healthz";
    defined(my $pid = fork()) or die "fork: $!";
    if ($pid == 0) {
      alarm 10;
      my $client = $server->accept or die "accept: $!";
      while (my $line = <$client>) { last if $line eq "\r\n"; }
      print $client "HTTP/1.1 $ENV{TEST_HTTP_CODE}\r\nLocation: http://127.0.0.1:" . $server->sockport . "/ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
      close $client or die "close response: $!";
      exit 0;
    }
    close $server;
    my $result = system(@ARGV, $url);
    waitpid($pid, 0);
    die "HTTP fixture failed" if $result == (47 << 8) && $? != 0;
    exit($result == -1 || ($result & 127) ? 1 : $result >> 8);
  ' -- curl --disable --noproxy '*' --max-time 5 --fail --location --max-redirs 0 --silent --output /dev/null --write-out '%{http_code}') || r_status=$?
  if [ "$r_status" -ne 47 ] || [ "$r_code" != "${redir%% *}" ]; then
    printf 'expected curl --max-redirs 0 to exit 47 on HTTP %s, got exit %s and HTTP %s\n' "${redir%% *}" "$r_status" "$r_code" >&2
    exit 1
  fi
done
