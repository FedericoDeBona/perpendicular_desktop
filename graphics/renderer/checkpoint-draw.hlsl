float4 vertex_main(uint vertex : SV_VertexID) : SV_Position
{
    float x = vertex == 1 ? 3.0 : -1.0;
    float y = vertex == 2 ? -3.0 : 1.0;
    return float4(x, y, 0.5, 1.0);
}

float4 pixel_main() : SV_Target
{
    return float4(1.0, 1.0, 0.0, 1.0);
}
