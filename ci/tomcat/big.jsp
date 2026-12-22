<%@ page contentType="text/plain" session="false" trimDirectiveWhitespaces="true" buffer="none" %>
<%
    // ?lines=N writes N lines of 32 bytes each, the line number padded to
    // 31 digits.  ci/tomcat.sh builds the same text with awk and compares
    // digests, so a chunk lost, doubled or moved between two AJP packets
    // shows as a mismatch and not only as a wrong length.
    int lines = Integer.parseInt(request.getParameter("lines"));
    StringBuilder sb = new StringBuilder(32 * 1024);
    for (int i = 0; i < lines; i++) {
        sb.append(String.format("%031d\n", i));
        if (sb.length() >= 32 * 1000) {
            out.write(sb.toString());
            sb.setLength(0);
        }
    }
    out.write(sb.toString());
%>
