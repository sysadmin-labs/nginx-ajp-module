<%@ page contentType="text/plain; charset=UTF-8" session="false" trimDirectiveWhitespaces="true"
    import="java.io.InputStream, java.security.MessageDigest, java.util.HexFormat" %>
<%
    // What the request looked like once it had come through AJP: the
    // method, how much body arrived and its digest, one request header,
    // and which AJP connection carried it.
    MessageDigest md = MessageDigest.getInstance("SHA-256");
    InputStream in = request.getInputStream();
    byte[] buf = new byte[65536];
    long length = 0;
    int n;
    while ((n = in.read(buf)) > 0) {
        md.update(buf, 0, n);
        length += n;
    }
    out.print("method=" + request.getMethod() + "\n");
    out.print("length=" + length + "\n");
    out.print("sha256=" + HexFormat.of().formatHex(md.digest()) + "\n");
    out.print("x-test=" + request.getHeader("X-Test") + "\n");
    out.print("connection=" + request.getServletConnection().getConnectionId() + "\n");
    out.print("auth-type=" + request.getAuthType() + "\n");
    out.print("remote-user=" + request.getRemoteUser() + "\n");
%>
