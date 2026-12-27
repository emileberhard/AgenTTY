agentty_log_line() {
  "$HOME/.agentty/libexec/agentty-notify" host-log wrapper "$*" 2>/dev/null || true
}
