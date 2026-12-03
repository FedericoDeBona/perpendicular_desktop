using System;
using System.Collections.Generic;
using System.Linq;
using UnityEngine;
using Random = System.Random;

namespace LokFriends
{
    internal static class RankedPuzzle
    {
        private const string AllowedLetters = "ADHIJKLMOPQRSTUVZ";
        // Native seeds checked again by the same search if selection uses up its budget.
        private static readonly int[] OpeningSeeds = { 6, 31, 49, 53, 54, 75, 76, 78, 84, 92 };
        private static readonly int[] ChainSeeds = { 183, 204, 286, 360, 391, 444, 458, 595, 650, 712 };

        public static GenLevel Generate(int slot, int seed)
        {
            var random = new Random(seed);
            UnityEngine.Random.State previous = UnityEngine.Random.state;
            try
            {
                int candidateBudget = slot == 1 ? 48 : 160;
                for (int attempt = 0; attempt < candidateBudget; attempt++)
                {
                    GenLevel level;
                    if (TryCandidate(slot, random.Next(), out level))
                        return level;
                }

                int[] fallback = slot == 1 ? OpeningSeeds : ChainSeeds;
                int start = random.Next(fallback.Length);
                for (int offset = 0; offset < fallback.Length; offset++)
                {
                    GenLevel level;
                    if (TryCandidate(slot, fallback[(start + offset) % fallback.Length], out level))
                        return level;
                }
            }
            finally
            {
                UnityEngine.Random.state = previous;
            }
            throw new InvalidOperationException("No admissible custom puzzle could be generated.");
        }

        private static bool TryCandidate(int slot, int seed, out GenLevel level)
        {
            LOKGenerator.SetSeed(seed);
            level = LOKGenerator.GenerateLevel(slot == 1 ? 0 : 2, true, true, true, false, false);
            GenLevelBoard board = level.GetLastBoard();
            if (board.maxx - board.minx > 12 || board.maxy - board.miny > 12 ||
                board.tiles.Count == 0 || board.tiles.Count > 63)
                return false;

            // This alphabet excludes wildcards, arrows and every power except
            // LOK, TLAK and TA. LOLO and OLKO need at least two O tiles.
            int oCount = 0;
            foreach (GenLevelTile tile in board.tiles)
            {
                if (tile.value.Length != 1 || AllowedLetters.IndexOf(tile.value[0]) < 0 ||
                    (tile.value[0] == 'O' && ++oCount > 1))
                    return false;
            }
            return new BoardSearch(board).Accepts(slot);
        }

        private sealed class BoardSearch
        {
            private const int Impossible = int.MaxValue;
            private const int StateBudget = 1800;
            private static readonly string[] Words = { "LOK", "TLAK", "TA" };
            private static readonly Vector2Int[] Directions = {
                Vector2Int.right, Vector2Int.up, Vector2Int.left, Vector2Int.down
            };

            private readonly GenLevelTile[] tiles;
            private readonly int[,] neighbours;
            private readonly ulong[] letterMasks = new ulong[26];
            private readonly ulong fullBoard;
            private readonly HashSet<ulong> openingWords = new HashSet<ulong>();
            private readonly Dictionary<ulong, Solution> solutions = new Dictionary<ulong, Solution>();
            private bool exhausted;

            private struct Move
            {
                public readonly ulong Word;
                public readonly ulong Remaining;

                public Move(ulong word, ulong remaining)
                {
                    Word = word;
                    Remaining = remaining;
                }
            }

            private struct Solution
            {
                public readonly int Turns;
                public readonly int HiddenWords;

                public Solution(int turns, int hiddenWords)
                {
                    Turns = turns;
                    HiddenWords = hiddenWords;
                }
            }

            public BoardSearch(GenLevelBoard board)
            {
                tiles = board.tiles.ToArray();
                neighbours = new int[tiles.Length, Directions.Length];
                fullBoard = (1UL << tiles.Length) - 1;

                var positions = new Dictionary<Vector2Int, int>();
                for (int i = 0; i < tiles.Length; i++)
                {
                    positions.Add(tiles[i].pos, i);
                    letterMasks[tiles[i].value[0] - 'A'] |= Bit(i);
                }

                for (int i = 0; i < tiles.Length; i++)
                {
                    for (int d = 0; d < Directions.Length; d++)
                    {
                        int neighbour = -1;
                        Vector2Int position = tiles[i].pos + Directions[d];
                        while (position.x >= board.minx && position.x <= board.maxx &&
                            position.y >= board.miny && position.y <= board.maxy)
                        {
                            if (positions.TryGetValue(position, out neighbour))
                                break;
                            neighbour = -1;
                            position += Directions[d];
                        }
                        neighbours[i, d] = neighbour;
                    }
                }
            }

            public bool Accepts(int slot)
            {
                List<Move> openings = Moves(fullBoard).ToList();
                foreach (Move move in openings)
                    openingWords.Add(move.Word);

                Solution best = Solve(fullBoard);
                if (exhausted || best.Turns == Impossible || best.Turns < (slot == 1 ? 3 : 4))
                    return false;

                // A legal opening is consequential if its resulting state
                // cannot reach any shortest solution.
                bool consequentialOpening = openings.Any(move =>
                    Solve(move.Remaining).Turns > best.Turns - 1);
                return consequentialOpening && (slot == 1 || best.HiddenWords >= 2);
            }

            private Solution Solve(ulong remaining)
            {
                if (remaining == 0)
                    return new Solution(0, 0);

                Solution known;
                if (solutions.TryGetValue(remaining, out known))
                    return known;

                var best = new Solution(Impossible, 0);
                if (exhausted || solutions.Count >= StateBudget)
                {
                    exhausted = true;
                    return best;
                }
                // Every move removes letters, so no recursion can return to
                // this state. Reserve its budget before exploring children.
                solutions.Add(remaining, best);
                foreach (Move move in Moves(remaining))
                {
                    Solution next = Solve(move.Remaining);
                    if (exhausted)
                        break;
                    if (next.Turns == Impossible)
                        continue;

                    int turns = next.Turns + 1;
                    int hidden = next.HiddenWords + (openingWords.Contains(move.Word) ? 0 : 1);
                    if (turns < best.Turns || (turns == best.Turns && hidden < best.HiddenWords))
                        best = new Solution(turns, hidden);
                }
                solutions[remaining] = best;
                return best;
            }

            private IEnumerable<Move> Moves(ulong remaining)
            {
                for (int i = 0; i < tiles.Length; i++)
                {
                    if ((remaining & Bit(i)) == 0)
                        continue;
                    foreach (string word in Words)
                    {
                        if (tiles[i].value[0] != word[0])
                            continue;
                        for (int d = 0; d < Directions.Length; d++)
                        {
                            ulong spell = ReadWord(word, remaining, i, d);
                            if (spell == 0)
                                continue;
                            ulong targets = remaining & ~spell;
                            if (targets == 0)
                                yield return new Move(spell, 0);
                            else
                            {
                                foreach (ulong afterEffect in ApplyPower(word, targets))
                                    yield return new Move(spell, afterEffect);
                            }
                        }
                    }
                }
            }

            private ulong ReadWord(string word, ulong remaining, int index, int direction)
            {
                ulong result = Bit(index);
                for (int letter = 1; letter < word.Length; letter++)
                {
                    index = Next(index, direction, remaining);
                    if (index < 0 || tiles[index].value[0] != word[letter])
                        return 0;
                    result |= Bit(index);
                }
                return result;
            }

            private IEnumerable<ulong> ApplyPower(string word, ulong targets)
            {
                if (word == "TA")
                {
                    foreach (ulong mask in letterMasks)
                    {
                        if ((targets & mask) != 0)
                            yield return targets & ~mask;
                    }
                    yield break;
                }

                for (int i = 0; i < tiles.Length; i++)
                {
                    ulong first = Bit(i);
                    if ((targets & first) == 0)
                        continue;
                    if (word == "LOK")
                    {
                        yield return targets & ~first;
                        continue;
                    }
                    // Visit each pair once by looking right and up.
                    for (int d = 0; d < 2; d++)
                    {
                        int second = Next(i, d, targets);
                        if (second >= 0)
                            yield return targets & ~(first | Bit(second));
                    }
                }
            }

            private int Next(int index, int direction, ulong remaining)
            {
                int next = neighbours[index, direction];
                while (next >= 0 && (remaining & Bit(next)) == 0)
                    next = neighbours[next, direction];
                return next;
            }

            private static ulong Bit(int index)
            {
                return 1UL << index;
            }
        }
    }
}
