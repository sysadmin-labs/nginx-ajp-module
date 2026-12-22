<%@ page contentType="text/plain" session="false" trimDirectiveWhitespaces="true" buffer="none" %>
<%
    // Commits a response announcing more than it will send, sends part of
    // it, and then fails.  The response is committed, so Tomcat cannot
    // turn the failure into an error page; it has to drop the connection.
    response.setContentLength(1000000);
    StringBuilder sb = new StringBuilder();
    for (int i = 0; i < 1000; i++) {
        sb.append(String.format("%031d\n", i));
    }
    out.write(sb.toString());
    out.flush();
    throw new IllegalStateException("ci/tomcat.sh: abort.jsp gives up on purpose");
%>
