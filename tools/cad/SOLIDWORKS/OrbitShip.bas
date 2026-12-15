Attribute VB_Name = "OrbitShip"
Option Explicit
' Import this module into a SOLIDWORKS VBA macro. Exports the active configuration.
' Face tessellation and translation are both read in SOLIDWORKS system units (m).
Private stream As Object
Private definitions As Object
Private bodiesWritten As Long
Private numberOfTriangles As Long

Private Function quoted(ByVal value As String) As String
    Dim i As Long
    value = Replace(value, "\", "\\")
    value = Replace(value, Chr(34), "\" & Chr(34))
    For i = 0 To 31
        value = Replace(value, Chr(i), " ")
    Next i
    quoted = Chr(34) & value & Chr(34)
End Function

Private Function num(ByVal x As Double) As String
    ' Str$ always uses a decimal point, even in comma-decimal locales.
    Dim s As String
    s = Trim$(Str$(x))
    If Left$(s, 1) = "." Then s = "0" & s
    If Left$(s, 2) = "-." Then s = "-0" & Mid$(s, 2)
    num = s
End Function

Private Function transformJSON(ByVal transform As Object) As String
    If transform Is Nothing Then
        transformJSON = "[1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1]"
        Exit Function
    End If
    Dim a As Variant, result As String, i As Long
    a = transform.ArrayData
    result = "["
    For i = 0 To 8 Step 3
        result = result & num(a(i) * a(12)) & "," & num(a(i + 1) * a(12)) & "," & num(a(i + 2) * a(12)) & ",0,"
    Next i
    transformJSON = result & num(a(9)) & "," & num(a(10)) & "," & num(a(11)) & ",1]"
End Function

Private Sub writeBodies(ByVal bodies As Variant, ByVal path As String, ByVal ref As String, _
                        ByVal definition As String, ByVal matrix As String, ByVal hint As String)
    If IsEmpty(bodies) Then Exit Sub
    Dim parts As Variant, branch As String, i As Long, j As Long, k As Long, n As Long
    Dim body As Object, faces As Variant, face As Object, xyz As Variant, line As String
    Dim key As String, uid As String
    parts = Split(path, "/")
    For i = 0 To UBound(parts)
        If i > 0 Then branch = branch & ","
        branch = branch & quoted(parts(i))
    Next i
    For i = 0 To UBound(bodies)
        Set body = bodies(i)
        If body.Visible Then
            key = definition & "/" & body.Name
            If Not definitions.Exists(key) Then definitions.Add key, definitions.Count
            uid = ""
            If Len(ref) > 0 Then uid = ref & "/" & body.Name
            If bodiesWritten > 0 Then stream.WriteText ","
            bodiesWritten = bodiesWritten + 1
            If bodiesWritten > 4096 Then Err.Raise 5, , "Too many solids."
            stream.WriteText "{""name"":" & quoted(body.Name) & ",""branch"":[" & branch & "],""type"":" & quoted(hint) & _
                ",""definition"":""body_" & CStr(definitions(key)) & """,""id"":" & quoted(uid) & _
                ",""matrix"":" & matrix & ",""positions"":["
            faces = body.GetFaces
            n = 0
            For j = 0 To UBound(faces)
                Set face = faces(j)
                xyz = face.GetTessTriangles(True)
                If IsEmpty(xyz) Then Err.Raise 5, , "Missing face tessellation. Rebuild the assembly."
                numberOfTriangles = numberOfTriangles + (UBound(xyz) + 1) \ 9
                If numberOfTriangles > 1000000 Then Err.Raise 5, , "Too many triangles."
                line = ""
                For k = 0 To UBound(xyz)
                    If n > 0 Then line = line & ","
                    line = line & num(CDbl(xyz(k)))
                    n = n + 1
                    If Len(line) > 8192 Then
                        stream.WriteText line
                        line = ""
                    End If
                Next k
                stream.WriteText line
            Next j
            If n = 0 Or n Mod 9 <> 0 Then Err.Raise 5, , "Invalid face triangles."
            stream.WriteText "]}"
        End If
    Next i
End Sub

Private Sub walk(ByVal parent As Object)
    Dim children As Variant, i As Long, child As Object, model As Object
    Dim bodies As Variant, info As Variant, hint As String, config As String
    children = parent.GetChildren
    If IsEmpty(children) Then Exit Sub
    For i = 0 To UBound(children)
        Set child = children(i)
        If Not child.IsSuppressed And child.Visible <> 0 Then
            Set model = child.GetModelDoc2
            If model Is Nothing Then Err.Raise 5, , "Resolve lightweight components before export."
            If model.GetType = 2 Then
                walk child
            ElseIf model.GetType = 1 Then
                config = child.ReferencedConfiguration
                bodies = child.GetBodies3(0, info)
                hint = model.CustomInfo2(config, "TOG_TYPE")
                If Len(hint) = 0 Then hint = model.CustomInfo2("", "TOG_TYPE")
                writeBodies bodies, child.Name2, child.ComponentReference, _
                    model.GetPathName & "|" & config, transformJSON(child.Transform2), hint
            End If
        End If
    Next i
End Sub

Public Sub main()
    On Error GoTo failed
    Dim app As Object, doc As Object, root As Object, file As String
    Dim bodies As Variant
    Set app = Application.SldWorks
    Set doc = app.ActiveDoc
    If doc Is Nothing Then Err.Raise 5, , "Open a part or assembly first."
    file = InputBox("Full output file path (.togcad). Existing files will not be replaced.", "OrbitShip", doc.GetPathName & ".togcad")
    If Len(file) = 0 Then Exit Sub
    If LCase$(Right$(file, 7)) <> ".togcad" Then file = file & ".togcad"
    Set stream = CreateObject("ADODB.Stream")
    stream.Type = 2
    stream.Charset = "utf-8"
    stream.Open
    Set definitions = CreateObject("Scripting.Dictionary")
    bodiesWritten = 0
    numberOfTriangles = 0
    stream.WriteText "{""schema"":""the_orbit_game.cad.v1"",""units"":""m"",""objects"":["
    Select Case doc.GetType
        Case 1
            bodies = doc.GetBodies2(0, True)
            writeBodies bodies, doc.GetTitle, "", "part", transformJSON(Nothing), doc.CustomInfo2("", "TOG_TYPE")
        Case 2
            Set root = doc.ConfigurationManager.ActiveConfiguration.GetRootComponent3(True)
            walk root
        Case Else
            Err.Raise 5, , "Open a part or assembly first."
    End Select
    If bodiesWritten = 0 Then Err.Raise 5, , "No visible solids."
    stream.WriteText "]}"
    If stream.Size > 67108864 Then Err.Raise 5, , "File exceeds 64 MiB. Simplify the assembly first."
    stream.SaveToFile file, 1
    stream.Close
    MsgBox CStr(bodiesWritten) & " solids exported to " & file
    Exit Sub
failed:
    MsgBox "Export failed. " & Err.Description
    On Error Resume Next
    If Not stream Is Nothing Then stream.Close
End Sub
