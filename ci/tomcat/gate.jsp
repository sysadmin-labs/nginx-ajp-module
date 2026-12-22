<%@ page contentType="text/plain" session="false" trimDirectiveWhitespaces="true"
    import="java.nio.file.Files, java.nio.file.Path" %>
<%
    // Holds a request until the driver lets it go.  On entry it leaves
    // <dir>/entered-<tag>, then it waits for <dir>/release-<tag>, so the
    // driver can act while the request is known to be inside Tomcat and
    // no sleep has to guess how long that takes.  Thirty seconds is the
    // bound after which it gives up and answers anyway.
    String tag = request.getParameter("tag");
    if (tag == null || !tag.matches("[a-z0-9]+")) {
        response.sendError(400);
        return;
    }
    Path dir = Path.of(System.getProperty("ajptest.dir"));
    Files.writeString(dir.resolve("entered-" + tag), "");
    Path release = dir.resolve("release-" + tag);
    long deadline = System.currentTimeMillis() + 30000;
    while (!Files.exists(release) && System.currentTimeMillis() < deadline) {
        Thread.sleep(20);
    }
    out.print((Files.exists(release) ? "released " : "timed out ") + tag + "\n");
%>
